import XCTest
@testable import VibeBarCore

final class KimiParserTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_715_000_000)

    func testParsesWeeklyAndRateLimit() throws {
        let json = """
        {
          "usages": [
            {
              "scope": "FEATURE_CODING",
              "detail": {
                "limit": "1000",
                "used": "234",
                "remaining": "766",
                "resetTime": "2026-05-15T00:00:00Z"
              },
              "limits": [
                {
                  "window": {"duration": 5, "timeUnit": "HOUR"},
                  "detail": {
                    "limit": "100",
                    "used": "12",
                    "remaining": "88",
                    "resetTime": "2026-05-08T20:00:00Z"
                  }
                }
              ]
            }
          ]
        }
        """
        let snap = try KimiResponseParser.parse(data: Data(json.utf8), now: now)
        XCTAssertEqual(snap.buckets.count, 2)

        XCTAssertEqual(snap.buckets[0].title, "Weekly")
        XCTAssertEqual(snap.buckets[0].usedPercent, 23.4, accuracy: 0.01)
        XCTAssertNotNil(snap.buckets[0].resetAt)

        XCTAssertEqual(snap.buckets[1].title, "5 Hours")
        XCTAssertEqual(snap.buckets[1].usedPercent, 12.0, accuracy: 0.01)
        XCTAssertEqual(snap.buckets[1].rawWindowSeconds, 5 * 3600)
    }

    func testMissingRateLimitWindowDefaultsToFiveHours() throws {
        let json = """
        {
          "usages": [
            {
              "scope": "FEATURE_CODING",
              "detail": {
                "limit": "1000",
                "used": "200",
                "remaining": "800"
              },
              "limits": [
                {
                  "detail": {
                    "limit": "100",
                    "used": "50",
                    "remaining": "50"
                  }
                }
              ]
            }
          ]
        }
        """
        let snap = try KimiResponseParser.parse(data: Data(json.utf8), now: now)

        XCTAssertEqual(snap.buckets[1].title, "5 Hours")
        XCTAssertEqual(snap.buckets[1].shortLabel, "5 Hours")
        XCTAssertEqual(snap.buckets[1].rawWindowSeconds, 5 * 3600)
    }

    func testUnknownRateLimitWindowDefaultsToFiveHours() throws {
        let json = """
        {
          "usages": [
            {
              "scope": "FEATURE_CODING",
              "detail": {
                "limit": "1000",
                "used": "200",
                "remaining": "800"
              },
              "limits": [
                {
                  "window": {"duration": 1, "timeUnit": "SESSION"},
                  "detail": {
                    "limit": "100",
                    "used": "50",
                    "remaining": "50"
                  }
                }
              ]
            }
          ]
        }
        """
        let snap = try KimiResponseParser.parse(data: Data(json.utf8), now: now)

        XCTAssertEqual(snap.buckets[1].title, "5 Hours")
        XCTAssertEqual(snap.buckets[1].shortLabel, "5 Hours")
        XCTAssertEqual(snap.buckets[1].rawWindowSeconds, 5 * 3600)
    }

    func testPrefixedMinuteWindowResolvesToFiveHours() {
        let window = KimiAPIWindow(duration: 300, timeUnit: "TIME_UNIT_MINUTE")

        XCTAssertEqual(window.windowSeconds, 5 * 3600)
        XCTAssertEqual(window.title, "5 Hours")
        XCTAssertEqual(window.shortLabel, "5h")
    }

    func testParsesSharedMonthlySubscriptionBalance() throws {
        let json = """
        {
          "subscriptionBalance": {
            "feature": "FEATURE_OMNI",
            "type": "SUBSCRIPTION",
            "amountUsedRatio": 0.42,
            "kimiCodeUsedRatio": 0.91,
            "expireTime": "2026-09-02T00:00:00Z"
          }
        }
        """

        let bucket = try XCTUnwrap(
            KimiResponseParser.parseMonthly(data: Data(json.utf8))
        )
        XCTAssertEqual(bucket.id, "kimi.monthly")
        XCTAssertEqual(bucket.title, "Monthly")
        XCTAssertEqual(bucket.shortLabel, "Monthly")
        XCTAssertEqual(bucket.usedPercent, 42, accuracy: 0.001)
        XCTAssertEqual(bucket.rawWindowSeconds, 30 * 86_400)
        XCTAssertEqual(
            bucket.resetAt,
            ISO8601DateFormatter().date(from: "2026-09-02T00:00:00Z")
        )
    }

    func testParsesMembershipStatsInStableBucketOrder() throws {
        let snap = try KimiResponseParser.parseMembership(data: membershipStatsJSON)

        XCTAssertEqual(snap.buckets.map(\.id), ["kimi.weekly", "kimi.rate", "kimi.monthly"])
        XCTAssertEqual(snap.buckets[0].usedPercent, 34, accuracy: 0.001)
        XCTAssertEqual(snap.buckets[1].usedPercent, 12, accuracy: 0.001)
        XCTAssertEqual(snap.buckets[2].usedPercent, 56, accuracy: 0.001)
        XCTAssertEqual(snap.buckets.map(\.rawWindowSeconds), [7 * 86_400, 5 * 3_600, 30 * 86_400])
    }

    func testMembershipPrimaryDoesNotCallLegacy() async throws {
        let recorder = KimiRequestRecorder(responses: [
            "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats": .success(membershipStatsJSON)
        ])

        let snap = try await KimiQuotaAdapter.fetchSnapshot(
            authToken: "synthetic.header.signature",
            queriedAt: now,
            request: { request in try await recorder.data(for: request) }
        )

        XCTAssertEqual(snap.buckets.map(\.id), ["kimi.weekly", "kimi.rate", "kimi.monthly"])
        let requestedPaths = await recorder.requestedPaths()
        XCTAssertEqual(requestedPaths, [
            "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats"
        ])
    }

    func testMembershipWithoutWeeklyDoesNotRequestLegacyWhenFiveHourExists() async throws {
        let membership = Data("""
        {"ratelimitCode5h":{"ratio":0.12},"subscriptionBalance":{
          "feature":"FEATURE_OMNI","type":"SUBSCRIPTION","amountUsedRatio":0.56}}
        """.utf8)
        let membershipPath = "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats"
        let recorder = KimiRequestRecorder(responses: [membershipPath: .success(membership)])

        let snapshot = try await KimiQuotaAdapter.fetchSnapshot(
            authToken: "synthetic.header.signature",
            queriedAt: now,
            request: { try await recorder.data(for: $0) }
        )

        XCTAssertEqual(snapshot.buckets.map(\.id), ["kimi.rate", "kimi.monthly"])
        let paths = await recorder.requestedPaths()
        XCTAssertEqual(paths, [membershipPath])
    }

    func testMembershipWithoutWeeklyOnlySupplementsFiveHourFromLegacy() async throws {
        let membership = Data("""
        {"subscriptionBalance":{"feature":"FEATURE_OMNI","type":"SUBSCRIPTION","amountUsedRatio":0.56}}
        """.utf8)
        let recorder = KimiRequestRecorder(responses: [
            "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats": .success(membership),
            "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages": .success(legacyUsageJSON)
        ])

        let snapshot = try await KimiQuotaAdapter.fetchSnapshot(
            authToken: "synthetic.header.signature",
            queriedAt: now,
            request: { try await recorder.data(for: $0) }
        )

        XCTAssertEqual(snapshot.buckets.map(\.id), ["kimi.rate", "kimi.monthly"])
        XCTAssertEqual(snapshot.buckets.first?.usedPercent, 12)
    }

    func testMembershipRejectsWeeklyPlaceholdersButKeepsZeroUsageWithPositiveLimit() throws {
        for weekly in [
            #"{}"#,
            #"{"enabled":true,"ratio":0,"resetTime":"2026-08-25T01:47:00Z"}"#,
            #"{"limit":"0","ratio":0.15,"resetTime":"2026-08-25T01:47:00Z"}"#,
            #"{"ratio":0.15,"resetTime":"invalid"}"#,
            #"{"enabled":false,"ratio":0.15,"resetTime":"2026-08-25T01:47:00Z"}"#
        ] {
            let data = Data("""
            {"ratelimitCode7d":\(weekly),"ratelimitCode5h":{"ratio":0.12}}
            """.utf8)
            XCTAssertEqual(try KimiResponseParser.parseMembership(data: data).buckets.map(\.id), ["kimi.rate"], weekly)
        }

        let data = Data("""
        {"ratelimitCode7d":{"limit":100,"ratio":0,"resetTime":"2026-08-25T01:47:00Z"}}
        """.utf8)
        let snapshot = try KimiResponseParser.parseMembership(data: data)
        XCTAssertEqual(snapshot.buckets.map(\.id), ["kimi.weekly"])
        XCTAssertEqual(snapshot.buckets.first?.usedPercent, 0)
    }

    func testMembershipDropsZeroWeeklyWhenFiveHourUsageFallsWithinWeek() throws {
        let data = Data("""
        {
          "ratelimitCode7d": {"enabled":true,"limit":100,"ratio":0,"resetTime":"2026-08-25T01:47:00Z"},
          "ratelimitCode5h": {"enabled":true,"ratio":0.34,"resetTime":"2026-08-24T01:47:00Z"},
          "subscriptionBalance": {"feature":"FEATURE_OMNI","type":"SUBSCRIPTION","amountUsedRatio":0.43}
        }
        """.utf8)

        let snapshot = try KimiResponseParser.parseMembership(data: data)
        XCTAssertEqual(snapshot.buckets.map(\.id), ["kimi.rate", "kimi.monthly"])
        XCTAssertEqual(snapshot.buckets.map(\.usedPercent), [34, 43])
    }

    func testMembershipKeepsZeroWeeklyWhenResetFallsInsideFiveHourWindow() throws {
        let data = Data("""
        {
          "ratelimitCode7d": {"limit":100,"ratio":0,"resetTime":"2026-08-31T01:47:00Z"},
          "ratelimitCode5h": {"ratio":0.34,"resetTime":"2026-08-24T05:47:00Z"}
        }
        """.utf8)

        let snapshot = try KimiResponseParser.parseMembership(data: data)
        XCTAssertEqual(snapshot.buckets.map(\.id), ["kimi.weekly", "kimi.rate"])
        XCTAssertEqual(snapshot.buckets.map(\.usedPercent), [0, 34])
    }

    func testMembershipKeepsZeroWeeklyWhenFiveHourResetIsMissing() throws {
        let data = Data("""
        {
          "ratelimitCode7d": {"limit":100,"ratio":0,"resetTime":"2026-08-25T01:47:00Z"},
          "ratelimitCode5h": {"ratio":0.34}
        }
        """.utf8)

        let snapshot = try KimiResponseParser.parseMembership(data: data)
        XCTAssertEqual(snapshot.buckets.map(\.id), ["kimi.weekly", "kimi.rate"])
    }

    func testMembershipKeepsZeroWeeklyWhenFiveHourIsAlsoZero() throws {
        let data = Data("""
        {
          "ratelimitCode7d": {"enabled":true,"limit":100,"ratio":0,"resetTime":"2026-08-31T01:47:00Z"},
          "ratelimitCode5h": {"enabled":true,"ratio":0,"resetTime":"2026-08-24T06:47:00Z"},
          "subscriptionBalance": {"feature":"FEATURE_OMNI","type":"SUBSCRIPTION","amountUsedRatio":0.43}
        }
        """.utf8)

        let snapshot = try KimiResponseParser.parseMembership(data: data)
        XCTAssertEqual(snapshot.buckets.map(\.id), ["kimi.weekly", "kimi.rate", "kimi.monthly"])
        XCTAssertEqual(snapshot.buckets.first?.usedPercent, 0)
    }

    func testMembershipWithOnlyWeeklyPlaceholderStillBlocksLegacyWeekly() async throws {
        let membership = Data(#"{"ratelimitCode7d":{"ratio":0}}"#.utf8)
        let recorder = KimiRequestRecorder(responses: [
            "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats": .success(membership),
            "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages": .success(legacyUsageJSON)
        ])

        let snapshot = try await KimiQuotaAdapter.fetchSnapshot(
            authToken: "synthetic.header.signature",
            queriedAt: now,
            request: { try await recorder.data(for: $0) }
        )

        XCTAssertEqual(snapshot.buckets.map(\.id), ["kimi.rate"])
    }

    func testMembershipWithNoUsableQuotaPropagatesBillingFailure() async throws {
        let membership = Data(#"{"ratelimitCode7d":{"ratio":0}}"#.utf8)
        let recorder = KimiRequestRecorder(responses: [
            "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats": .success(membership),
            "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages": .failure(.network("timeout"))
        ])

        do {
            _ = try await KimiQuotaAdapter.fetchSnapshot(
                authToken: "synthetic.header.signature",
                queriedAt: now,
                request: { try await recorder.data(for: $0) }
            )
            XCTFail("Expected the Billing timeout")
        } catch {
            XCTAssertEqual(error as? QuotaError, .network("timeout"))
        }
    }

    func testMembershipWithNoUsableQuotaRejectsBillingWeeklyOnly() async throws {
        let membership = Data(#"{"ratelimitCode7d":{"ratio":0}}"#.utf8)
        let billing = Data("""
        {"usages":[{"scope":"FEATURE_CODING","detail":{"limit":"1000","used":"234"}}]}
        """.utf8)
        let recorder = KimiRequestRecorder(responses: [
            "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats": .success(membership),
            "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages": .success(billing)
        ])

        do {
            _ = try await KimiQuotaAdapter.fetchSnapshot(
                authToken: "synthetic.header.signature",
                queriedAt: now,
                request: { try await recorder.data(for: $0) }
            )
            XCTFail("Expected a failure when Billing could only supply Weekly")
        } catch {
            XCTAssertEqual(error as? QuotaError, .parseFailure("Kimi response had no usable usage windows."))
        }
    }

    func testLegacyFallbackIgnoresWeeklyPlaceholdersAndMissingDetail() async throws {
        for detail in [
            "", #""detail":{},"#, #""detail":{"limit":0,"used":0},"#,
            #""detail":{"limit":"0","used":"0"},"#, #""detail":{"limit":"100"},"#
        ] {
            let data = Data("""
            {"usages":[{"scope":"FEATURE_CODING",\(detail)
              "limits":[{"detail":{"limit":"100","used":"12"}}]}]}
            """.utf8)
            let recorder = KimiRequestRecorder(responses: [
                "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats": .failure(.rateLimited),
                "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages": .success(data)
            ])

            let snapshot = try await KimiQuotaAdapter.fetchSnapshot(
                authToken: "synthetic.header.signature",
                queriedAt: now,
                request: { try await recorder.data(for: $0) }
            )

            XCTAssertEqual(snapshot.buckets.map(\.id), ["kimi.rate"], detail)
        }
    }

    func testRefreshRequestMatchesTheWebClientProtocol() throws {
        let request = KimiQuotaAdapter.refreshRequest(
            accessToken: "synthetic.header.signature",
            refreshToken: "refresh.header.signature"
        )

        XCTAssertEqual(
            request.url?.absoluteString,
            "https://auth.kimi.com/api/account.gateway.v1.AuthService/RefreshToken"
        )
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "connect-protocol-version"), "1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-msh-platform"), "web")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let body = try XCTUnwrap(
            JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: String]
        )
        XCTAssertEqual(body, ["refresh_token": "refresh.header.signature"])
    }

    func testCredentialFailureRefreshesOnceAndRetriesQuota() async throws {
        let membershipPath = "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats"
        let legacyPath = "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages"
        let refreshPath = "/api/account.gateway.v1.AuthService/RefreshToken"
        let refreshedAccess = "refreshed.header.signature"
        let refreshedToken = "renewed.header.signature"
        let refreshJSON = Data("""
        {"accessToken":"\(refreshedAccess)","refreshToken":"\(refreshedToken)"}
        """.utf8)
        let queue = KimiRequestQueue([
            (membershipPath, .failure(.needsLogin)),
            (legacyPath, .failure(.needsLogin)),
            (refreshPath, .success(refreshJSON)),
            (membershipPath, .success(membershipStatsJSON))
        ])
        let credential = try XCTUnwrap(KimiCredential(
            accessToken: "expired.header.signature",
            refreshToken: "refresh.header.signature"
        ))

        let result = try await KimiQuotaAdapter.fetchSnapshotRefreshingCredential(
            credential: credential,
            queriedAt: now,
            request: { request in try await queue.data(for: request) }
        )

        XCTAssertTrue(result.didRefresh)
        XCTAssertEqual(result.credential.accessToken, refreshedAccess)
        XCTAssertEqual(result.credential.refreshToken, refreshedToken)
        XCTAssertEqual(
            result.snapshot.buckets.map(\.id),
            ["kimi.weekly", "kimi.rate", "kimi.monthly"]
        )
        let requestedPaths = await queue.requestedPaths()
        XCTAssertEqual(requestedPaths, [
            membershipPath,
            legacyPath,
            refreshPath,
            membershipPath
        ])
    }

    func testPartialMembershipUsesLegacyToFillMissingFiveHourWindow() async throws {
        let recorder = KimiRequestRecorder(responses: [
            "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats": .success(partialMembershipStatsJSON),
            "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages": .success(legacyUsageJSON)
        ])

        let snap = try await KimiQuotaAdapter.fetchSnapshot(
            authToken: "synthetic.header.signature",
            queriedAt: now,
            request: { request in try await recorder.data(for: request) }
        )

        XCTAssertEqual(snap.buckets.map(\.id), ["kimi.weekly", "kimi.rate", "kimi.monthly"])
        XCTAssertEqual(snap.buckets[0].usedPercent, 34, accuracy: 0.001)
        XCTAssertEqual(snap.buckets[1].usedPercent, 12, accuracy: 0.001)
        XCTAssertEqual(snap.buckets[2].usedPercent, 56, accuracy: 0.001)
        let requestedPaths = await recorder.requestedPaths()
        XCTAssertEqual(requestedPaths, [
            "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats",
            "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages"
        ])
    }

    func testPartialMembershipSurvivesFailedLegacySupplement() async throws {
        let recorder = KimiRequestRecorder(responses: [
            "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats": .success(partialMembershipStatsJSON),
            "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages": .failure(.needsLogin)
        ])

        let snap = try await KimiQuotaAdapter.fetchSnapshot(
            authToken: "synthetic.header.signature",
            queriedAt: now,
            request: { request in try await recorder.data(for: request) }
        )

        XCTAssertEqual(snap.buckets.map(\.id), ["kimi.weekly", "kimi.monthly"])
        XCTAssertEqual(snap.buckets[0].usedPercent, 34, accuracy: 0.001)
        XCTAssertEqual(snap.buckets[1].usedPercent, 56, accuracy: 0.001)
    }

    func testPartialMembershipSupplementCancellationPropagates() async throws {
        let membershipPath = "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats"
        let legacyPath = "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages"
        let recorder = KimiRequestRecorder(
            responses: [membershipPath: .success(partialMembershipStatsJSON)],
            cancelledPaths: [legacyPath]
        )

        do {
            _ = try await KimiQuotaAdapter.fetchSnapshot(
                authToken: "synthetic.header.signature",
                queriedAt: now,
                request: { request in try await recorder.data(for: request) }
            )
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "Expected CancellationError, got \(error)")
        }
    }

    func testMembershipParseFailureFallsBackToLegacyUsage() async throws {
        let recorder = KimiRequestRecorder(responses: [
            "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats": .success(Data("{}".utf8)),
            "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages": .success(legacyUsageJSON)
        ])

        let snap = try await KimiQuotaAdapter.fetchSnapshot(
            authToken: "synthetic.header.signature",
            queriedAt: now,
            request: { request in try await recorder.data(for: request) }
        )

        XCTAssertEqual(snap.buckets.map(\.id), ["kimi.weekly", "kimi.rate"])
        let requestedPaths = await recorder.requestedPaths()
        XCTAssertEqual(requestedPaths, [
            "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats",
            "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages"
        ])
    }

    func testMembershipCredentialFailureFallsBackToLegacyUsage() async throws {
        let recorder = KimiRequestRecorder(responses: [
            "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats": .failure(.needsLogin),
            "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages": .success(legacyUsageJSON)
        ])

        let snap = try await KimiQuotaAdapter.fetchSnapshot(
            authToken: "synthetic.header.signature",
            queriedAt: now,
            request: { request in try await recorder.data(for: request) }
        )

        XCTAssertEqual(snap.buckets.map(\.id), ["kimi.weekly", "kimi.rate"])
        let requestedPaths = await recorder.requestedPaths()
        XCTAssertEqual(requestedPaths, [
            "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats",
            "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages"
        ])
    }

    func testBothKimiEndpointsRejectCredentialAsNeedsLogin() async throws {
        let recorder = KimiRequestRecorder(responses: [
            "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats": .failure(.needsLogin),
            "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages": .failure(.needsLogin)
        ])

        do {
            _ = try await KimiQuotaAdapter.fetchSnapshot(
                authToken: "synthetic.header.signature",
                queriedAt: now,
                request: { request in try await recorder.data(for: request) }
            )
            XCTFail("Expected needsLogin")
        } catch let error as QuotaError {
            XCTAssertEqual(error, .needsLogin)
        }
    }

    func testMembershipCredentialErrorDoesNotMaskLegacyNetworkError() async throws {
        let recorder = KimiRequestRecorder(responses: [
            "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats": .failure(.needsLogin),
            "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages": .failure(.network("legacy unavailable"))
        ])

        do {
            _ = try await KimiQuotaAdapter.fetchSnapshot(
                authToken: "synthetic.header.signature",
                queriedAt: now,
                request: { request in try await recorder.data(for: request) }
            )
            XCTFail("Expected network error")
        } catch let error as QuotaError {
            XCTAssertEqual(error, .network("legacy unavailable"))
        }
    }

    func testLegacyCredentialErrorDoesNotMaskMembershipParseError() async throws {
        let parseError = QuotaError.parseFailure("membership changed")
        let recorder = KimiRequestRecorder(responses: [
            "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats": .failure(parseError),
            "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages": .failure(.needsLogin)
        ])

        do {
            _ = try await KimiQuotaAdapter.fetchSnapshot(
                authToken: "synthetic.header.signature",
                queriedAt: now,
                request: { request in try await recorder.data(for: request) }
            )
            XCTFail("Expected parse error")
        } catch let error as QuotaError {
            XCTAssertEqual(error, parseError)
        }
    }

    func testMembershipRateLimitStillFallsBackToLegacyUsage() async throws {
        let recorder = KimiRequestRecorder(responses: [
            "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats": .failure(.rateLimited),
            "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages": .success(legacyUsageJSON)
        ])

        let snap = try await KimiQuotaAdapter.fetchSnapshot(
            authToken: "synthetic.header.signature",
            queriedAt: now,
            request: { request in try await recorder.data(for: request) }
        )

        XCTAssertEqual(snap.buckets.map(\.id), ["kimi.weekly", "kimi.rate"])
    }

    func testMembershipTimeoutPreservesPrimaryErrorWhenLegacyAlsoFails() async throws {
        let membershipPath = "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats"
        let legacyPath = "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages"
        let recorder = KimiRequestRecorder(
            responses: [
                membershipPath: .success(membershipStatsJSON),
                legacyPath: .failure(.network("legacy unavailable"))
            ],
            // Membership never answers within the budget (the sleep ends only
            // when the timeout cancels it), so the timeout is the only way
            // out: a 50 ms answer used to race a 1 ms timer that a busy
            // machine could start late.
            delayNanoseconds: [membershipPath: 600_000_000_000]
        )

        do {
            _ = try await KimiQuotaAdapter.fetchSnapshot(
                authToken: "synthetic.header.signature",
                queriedAt: now,
                membershipTimeoutSeconds: 0.001,
                request: { request in try await recorder.data(for: request) }
            )
            XCTFail("Expected timeout")
        } catch let error as QuotaError {
            XCTAssertEqual(error, .network("timeout"))
        }
        // The legacy fallback ran. Whether the membership request was already
        // under way when the 1 ms timer fired is up to the scheduler (the
        // request runs in its own detached task), so its order is not asserted.
        let requestedPaths = await recorder.requestedPaths()
        XCTAssertEqual(requestedPaths.filter { $0 == legacyPath }.count, 1)
        XCTAssertTrue(Set(requestedPaths).isSubset(of: [membershipPath, legacyPath]))
    }

    func testMembershipCancellationDoesNotCallLegacy() async throws {
        let membershipPath = "/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats"
        let legacyPath = "/apiv2/kimi.gateway.billing.v1.BillingService/GetUsages"
        let recorder = KimiRequestRecorder(
            responses: [legacyPath: .success(legacyUsageJSON)],
            cancelledPaths: [membershipPath]
        )

        do {
            _ = try await KimiQuotaAdapter.fetchSnapshot(
                authToken: "synthetic.header.signature",
                queriedAt: now,
                request: { request in try await recorder.data(for: request) }
            )
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "Expected CancellationError, got \(error)")
        }
        let requestedPaths = await recorder.requestedPaths()
        XCTAssertEqual(requestedPaths, [membershipPath])
    }

    func testMonthlyIgnoresNonSubscriptionBalance() throws {
        let json = """
        {
          "subscriptionBalance": {
            "feature": "FEATURE_OMNI",
            "type": "GIFT",
            "amountUsedRatio": 0.42,
            "expireTime": "2026-09-02T00:00:00Z"
          }
        }
        """

        XCTAssertNil(try KimiResponseParser.parseMonthly(data: Data(json.utf8)))
    }

    func testMembershipStatsRequestUsesQuotaPageContract() throws {
        let token = "synthetic.header.signature"
        let request = KimiQuotaAdapter.membershipStatsRequest(authToken: token)

        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(
            request.url?.absoluteString,
            "https://www.kimi.com/apiv2/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats"
        )
        XCTAssertEqual(
            request.value(forHTTPHeaderField: "Referer"),
            "https://www.kimi.com/membership/subscription?tab=quota"
        )
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(token)")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "kimi-auth=\(token)")
        let body = try XCTUnwrap(request.httpBody)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertTrue(object.isEmpty)
    }

    func testNoCodingScopeThrowsParseFailure() {
        let json = """
        {
          "usages": [
            {"scope": "FEATURE_CHAT", "detail": {"limit": "100"}}
          ]
        }
        """
        XCTAssertThrowsError(try KimiResponseParser.parse(data: Data(json.utf8), now: now))
    }

    func testJWTSessionInfoExtraction() {
        // Synthetic JWT carrying device_id, ssid, sub claims.
        let payload = #"{"device_id":"d-123","ssid":"s-456","sub":"t-789"}"#
        let payloadB64 = Data(payload.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let token = "header.\(payloadB64).sig"

        let info = KimiSessionInfo.fromJWT(token)
        XCTAssertEqual(info.deviceId, "d-123")
        XCTAssertEqual(info.sessionId, "s-456")
        XCTAssertEqual(info.trafficId, "t-789")
    }

    func testJWTSessionInfoEmptyOnGarbage() {
        XCTAssertEqual(KimiSessionInfo.fromJWT("garbage").deviceId, nil)
        XCTAssertEqual(KimiSessionInfo.fromJWT("a.b").sessionId, nil)
    }

    private var membershipStatsJSON: Data {
        Data("""
        {
          "ratelimitCode5h": {
            "ratio": 0.12,
            "enabled": true,
            "resetTime": "2026-08-24T01:47:00Z"
          },
          "ratelimitCode7d": {
            "ratio": 0.34,
            "enabled": true,
            "resetTime": "2026-08-30T00:46:59Z"
          },
          "subscriptionBalance": {
            "feature": "FEATURE_OMNI",
            "type": "SUBSCRIPTION",
            "amountUsedRatio": 0.56,
            "kimiCodeUsedRatio": 0.20,
            "expireTime": "2026-09-02T00:00:00Z"
          }
        }
        """.utf8)
    }

    private var partialMembershipStatsJSON: Data {
        Data("""
        {
          "ratelimitCode7d": {
            "ratio": 0.34,
            "enabled": true,
            "resetTime": "2026-08-30T00:46:59Z"
          },
          "subscriptionBalance": {
            "feature": "FEATURE_OMNI",
            "type": "SUBSCRIPTION",
            "amountUsedRatio": 0.56,
            "expireTime": "2026-09-02T00:00:00Z"
          }
        }
        """.utf8)
    }

    private var legacyUsageJSON: Data {
        Data("""
        {
          "usages": [{
            "scope": "FEATURE_CODING",
            "detail": {"limit":"1000","used":"234","remaining":"766"},
            "limits": [{
              "window": {"duration":300,"timeUnit":"TIME_UNIT_MINUTE"},
              "detail": {"limit":"100","used":"12","remaining":"88"}
            }]
          }]
        }
        """.utf8)
    }
}

private actor KimiRequestRecorder {
    private let responses: [String: Result<Data, QuotaError>]
    private let cancelledPaths: Set<String>
    private let delayNanoseconds: [String: UInt64]
    private var paths: [String] = []

    init(
        responses: [String: Result<Data, QuotaError>],
        cancelledPaths: Set<String> = [],
        delayNanoseconds: [String: UInt64] = [:]
    ) {
        self.responses = responses
        self.cancelledPaths = cancelledPaths
        self.delayNanoseconds = delayNanoseconds
    }

    func data(for request: URLRequest) async throws -> Data {
        let path = request.url?.path ?? ""
        paths.append(path)
        if let delay = delayNanoseconds[path] {
            try await Task.sleep(nanoseconds: delay)
        }
        if cancelledPaths.contains(path) {
            throw CancellationError()
        }
        guard let response = responses[path] else {
            throw QuotaError.unknown("unexpected Kimi request")
        }
        return try response.get()
    }

    func requestedPaths() -> [String] { paths }
}

private actor KimiRequestQueue {
    private var responses: [(String, Result<Data, QuotaError>)]
    private var paths: [String] = []

    init(_ responses: [(String, Result<Data, QuotaError>)]) {
        self.responses = responses
    }

    func data(for request: URLRequest) throws -> Data {
        let path = request.url?.path ?? ""
        paths.append(path)
        guard !responses.isEmpty else {
            throw QuotaError.unknown("unexpected Kimi request")
        }
        let next = responses.removeFirst()
        guard next.0 == path else {
            throw QuotaError.unknown("expected \(next.0), got \(path)")
        }
        return try next.1.get()
    }

    func requestedPaths() -> [String] { paths }
}

final class MiniMaxParserTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_715_000_000)

    func testParsesCodingPlanRemains() throws {
        let json = """
        {
          "data": {
            "base_resp": {"status_code": 0, "status_msg": "ok"},
            "current_subscribe_title": "MiniMax Coding Plan Pro",
            "model_remains": [
              {
                "current_interval_total_count": 1000,
                "current_interval_usage_count": 234,
                "start_time": 1714400000,
                "end_time": 1715200000,
                "remains_time": 600
              }
            ]
          }
        }
        """
        let snap = try MiniMaxResponseParser.parse(data: Data(json.utf8), now: now)
        XCTAssertEqual(snap.planName, "MiniMax Coding Plan Pro")
        XCTAssertEqual(snap.buckets.count, 1)
        // MiniMax reports current_interval_usage_count as used:
        // used=234, remaining=766.
        XCTAssertEqual(snap.buckets[0].usedPercent, 23.4, accuracy: 0.01)
        XCTAssertEqual(snap.buckets[0].title, "5 Hours")
        XCTAssertEqual(snap.buckets[0].shortLabel, "5 Hours")
        XCTAssertEqual(snap.buckets[0].groupTitle, "766/1000 · 222 hours")
        XCTAssertNotNil(snap.buckets[0].resetAt)
        XCTAssertEqual(snap.buckets[0].rawWindowSeconds, 5 * 3600)
    }

    func testParsesRootLevelModelRemainsResponse() throws {
        let json = """
        {
          "model_remains": [
            {
              "start_time": 1771588800000,
              "end_time": 1771603200000,
              "remains_time": 5925660,
              "current_interval_total_count": 1500,
              "current_interval_usage_count": 1437,
              "model_name": "MiniMax-M2"
            }
          ],
          "base_resp": {
            "status_code": 0,
            "status_msg": "success"
          }
        }
        """
        let snap = try MiniMaxResponseParser.parse(data: Data(json.utf8), now: now)
        XCTAssertEqual(snap.buckets.count, 1)
        // used=1437, remaining=63.
        XCTAssertEqual(snap.buckets[0].usedPercent, 95.8, accuracy: 0.01)
        XCTAssertEqual(snap.buckets[0].title, "Text Generation")
        XCTAssertEqual(snap.buckets[0].groupTitle, "63/1500 · 5 hours")
        XCTAssertEqual(snap.buckets[0].rawWindowSeconds, 5 * 3600)
    }

    /// New TokenPlanMax shape (captured live from coding_plan/remains).
    /// The primary "general" model reports usage via
    /// `current_*_remaining_percent`, with the legacy `*_count` fields
    /// zeroed. A bonus "video" row keeps count fields but its real usage
    /// also lives in `remaining_percent` (100 = nothing used) — the raw
    /// `usage_count` is NOT "used" here. The old parser skipped the
    /// zero-count general row and rendered the video row at 100%.
    func testNewTokenPlanMaxRemainingPercentShape() throws {
        let json = """
        {
          "model_remains": [
            {
              "start_time": 1781697600000, "end_time": 1781712000000, "remains_time": 6989144,
              "current_interval_total_count": 0, "current_interval_usage_count": 0,
              "model_name": "general",
              "current_weekly_total_count": 0, "current_weekly_usage_count": 0,
              "weekly_start_time": 1781452800000, "weekly_end_time": 1782057600000, "weekly_remains_time": 352589144,
              "current_interval_status": 1, "current_interval_remaining_percent": 88,
              "current_weekly_status": 1, "current_weekly_remaining_percent": 82,
              "weekly_boost_permille": 1500
            },
            {
              "start_time": 1781625600000, "end_time": 1781712000000, "remains_time": 6989144,
              "current_interval_total_count": 3, "current_interval_usage_count": 3,
              "model_name": "video",
              "current_weekly_total_count": 21, "current_weekly_usage_count": 21,
              "weekly_start_time": 1781452800000, "weekly_end_time": 1782057600000,
              "current_interval_status": 1, "current_interval_remaining_percent": 100,
              "current_weekly_status": 1, "current_weekly_remaining_percent": 100
            }
          ],
          "base_resp": {"status_code": 0, "status_msg": "success"}
        }
        """
        let snap = try MiniMaxResponseParser.parse(data: Data(json.utf8), now: now)

        // The general row must NOT be skipped, and nothing should render
        // as ~100% (the old bug surfaced the video count row at 100%).
        XCTAssertFalse(
            snap.buckets.contains { $0.usedPercent >= 99 },
            "no window is near-exhausted; got \(snap.buckets.map(\.usedPercent))"
        )

        // Weekly = 100 - current_weekly_remaining_percent (82) = 18%.
        let weekly = snap.buckets.first { $0.rawWindowSeconds == 7 * 86_400 }
        XCTAssertNotNil(weekly, "weekly bucket should come from the general row")
        XCTAssertEqual(weekly?.usedPercent ?? -1, 18, accuracy: 0.5)

        // Two 5-hour buckets: general text (100-88 = 12%) and video bonus (0%).
        let fiveHourUsed = snap.buckets
            .filter { $0.rawWindowSeconds == 5 * 3600 }
            .map(\.usedPercent)
            .sorted()
        XCTAssertEqual(fiveHourUsed.count, 2)
        XCTAssertEqual(
            snap.buckets.first { $0.id.hasSuffix(".general") }?.title,
            "5 Hours"
        )
        XCTAssertEqual(fiveHourUsed.first ?? -1, 0, accuracy: 0.5)   // video: 100% remaining
        XCTAssertEqual(fiveHourUsed.last ?? -1, 12, accuracy: 0.5)   // general text: 12% used
    }

    func testPrefersChatModelRemainsOverMediaRows() throws {
        let json = """
        {
          "model_remains": [
            {
              "current_interval_total_count": 0,
              "current_interval_usage_count": 0,
              "model_name": "speech-2.8-hd"
            },
            {
              "current_interval_total_count": 1500,
              "current_interval_usage_count": 1200,
              "model_name": "MiniMax-M2.7"
            }
          ],
          "base_resp": {"status_code": 0}
        }
        """
        let snap = try MiniMaxResponseParser.parse(data: Data(json.utf8), now: now)
        // used=1200, remaining=300.
        XCTAssertEqual(snap.buckets[0].usedPercent, 80.0, accuracy: 0.01)
        XCTAssertEqual(snap.buckets[0].title, "Text Generation")
    }

    func testAuthenticationErrorMapsToNeedsLogin() {
        let json = """
        {
          "base_resp": {"status_code": 1004, "status_msg": "login fail: invalid API key"}
        }
        """
        XCTAssertThrowsError(try MiniMaxResponseParser.parse(data: Data(json.utf8), now: now)) { error in
            guard let qe = error as? QuotaError, case .needsLogin = qe else {
                XCTFail("Expected QuotaError.needsLogin, got \(error)")
                return
            }
        }
    }

    func testChinaMainlandRemainsRequestUsesOfficialTokenPlanEndpoint() {
        let region = MiniMaxRegion.chinaMainland

        XCTAssertEqual(
            region.remainsURLs.first?.absoluteString,
            "https://www.minimaxi.com/v1/token_plan/remains"
        )
        XCTAssertEqual(region.apiHost.absoluteString, "https://www.minimaxi.com")
        XCTAssertEqual(
            region.remainsURLs.last?.absoluteString,
            "https://www.minimaxi.com/v1/api/openplatform/coding_plan/remains"
        )
    }

    func testGlobalRemainsRequestUsesOfficialTokenPlanEndpoint() {
        let endpoints = MiniMaxRegion.global.remainsURLs.map(\.absoluteString)

        XCTAssertEqual(endpoints.first, "https://www.minimax.io/v1/token_plan/remains")
        XCTAssertTrue(endpoints.contains("https://api.minimax.io/v1/api/openplatform/coding_plan/remains"))
        XCTAssertTrue(endpoints.contains("https://www.minimax.io/v1/api/openplatform/coding_plan/remains"))
    }

    func testEnvironmentOverridesPrependMiniMaxRemainsURLs() {
        let endpoints = MiniMaxRegion.global.remainsURLs(environment: [
            "MINIMAX_REMAINS_URL": "https://minimax.example/remains",
            "MINIMAX_HOST": "minimax-host.example"
        ]).map(\.absoluteString)

        XCTAssertEqual(endpoints[0], "https://minimax.example/remains")
        XCTAssertEqual(endpoints[1], "https://minimax-host.example/v1/api/openplatform/coding_plan/remains")
        XCTAssertTrue(endpoints.contains("https://www.minimax.io/v1/token_plan/remains"))
    }

    func testRegionSettingSelectsMiniMaxPreferredRegion() {
        XCTAssertEqual(
            MiniMaxRegion.resolve(settings: MiscProviderSettings(region: "cn")),
            [.chinaMainland, .global]
        )
        XCTAssertEqual(
            MiniMaxRegion.resolve(settings: MiscProviderSettings(region: "global")),
            [.global, .chinaMainland]
        )
        XCTAssertEqual(
            MiniMaxRegion.resolve(settings: MiscProviderSettings(region: "www.minimaxi.com")),
            [.chinaMainland, .global]
        )
    }

    func testMissingModelRemainsThrowsParseFailure() {
        let json = """
        {
          "data": {
            "base_resp": {"status_code": 0},
            "current_subscribe_title": "Coding Plan Free"
          }
        }
        """
        XCTAssertThrowsError(try MiniMaxResponseParser.parse(data: Data(json.utf8), now: now)) { error in
            guard let qe = error as? QuotaError, case .parseFailure = qe else {
                XCTFail("Expected parseFailure, got \(error)")
                return
            }
        }
    }

    func testEpochInMillisecondsResetsAt() throws {
        let json = """
        {
          "data": {
            "base_resp": {"status_code": 0},
            "model_remains": [
              {
                "current_interval_total_count": 100,
                "current_interval_usage_count": 10,
                "end_time": 1715200000000
              }
            ]
          }
        }
        """
        let snap = try MiniMaxResponseParser.parse(data: Data(json.utf8), now: now)
        // used=10, remaining=90.
        XCTAssertEqual(snap.buckets[0].usedPercent, 10.0, accuracy: 0.01)
        let reset = snap.buckets[0].resetAt
        XCTAssertNotNil(reset)
        XCTAssertEqual(reset?.timeIntervalSince1970, 1_715_200_000)
    }

    func testParsesWeeklyWindowFromModelRemains() throws {
        let json = """
        {
          "data": {
            "base_resp": {"status_code": 0},
            "model_remains": [
              {
                "current_interval_total_count": 100,
                "current_interval_usage_count": 10,
                "current_weekly_total_count": 1000,
                "current_weekly_usage_count": 250,
                "weekly_end_time": 1715600000
              }
            ]
          }
        }
        """
        let snap = try MiniMaxResponseParser.parse(data: Data(json.utf8), now: now)
        XCTAssertEqual(snap.buckets.count, 2)
        XCTAssertEqual(snap.buckets[1].id, "minimax.weekly")
        XCTAssertEqual(snap.buckets[1].usedPercent, 25.0, accuracy: 0.01)
        XCTAssertEqual(snap.buckets[1].groupTitle, "750/1000 · weekly")
    }

    func testMapsEveryMiniMaxModelRemainServiceShownByCodexBar() throws {
        let json = """
        {
          "model_remains": [
            {
              "current_interval_total_count": 450,
              "current_interval_usage_count": 1,
              "model_name": "MiniMax-M2",
              "start_time": 1771588800000,
              "end_time": 1771603200000
            },
            {
              "current_interval_total_count": 19000,
              "current_interval_usage_count": 0,
              "model_name": "speech-02-hd"
            },
            {
              "current_interval_total_count": 3,
              "current_interval_usage_count": 0,
              "model_name": "hailuo-02-fast"
            },
            {
              "current_interval_total_count": 3,
              "current_interval_usage_count": 0,
              "model_name": "hailuo-02"
            },
            {
              "current_interval_total_count": 7,
              "current_interval_usage_count": 0,
              "model_name": "music-01"
            },
            {
              "current_interval_total_count": 100,
              "current_interval_usage_count": 0,
              "model_name": "lyrics_generation"
            },
            {
              "current_interval_total_count": 200,
              "current_interval_usage_count": 0,
              "model_name": "image-01"
            },
            {
              "current_interval_total_count": 450,
              "current_interval_usage_count": 0,
              "model_name": "coding-plan-search"
            }
          ],
          "base_resp": {"status_code": 0}
        }
        """
        let snap = try MiniMaxResponseParser.parse(data: Data(json.utf8), now: now)
        XCTAssertEqual(
            snap.buckets.map(\.title),
            [
                "Text Generation",
                "Text to Speech HD",
                "Video Generation Fast",
                "Video Generation Standard",
                "Music Generation",
                "Lyrics Generation",
                "Image Generation",
                "Web Search"
            ]
        )
        XCTAssertEqual(snap.buckets.map(\.shortLabel), Array(repeating: "5 Hours", count: 8))
        XCTAssertEqual(snap.buckets.first?.usedPercent ?? -1, 0.222, accuracy: 0.001)
        XCTAssertEqual(snap.buckets.first?.groupTitle, "449/450 · 5 hours")
    }

    func testParsesMiniMaxServiceUsageShape() throws {
        let json = """
        {
          "data": {
            "base_resp": {"status_code": 0},
            "current_subscribe_title": "MiniMax Coding Plan Pro",
            "services": [
              {
                "service_type": "coding",
                "window_type": "weekly",
                "usage": 25,
                "limit": 100,
                "reset_in_seconds": 3600
              }
            ]
          }
        }
        """
        let snap = try MiniMaxResponseParser.parse(data: Data(json.utf8), now: now)
        XCTAssertEqual(snap.planName, "MiniMax Coding Plan Pro")
        XCTAssertEqual(snap.buckets.count, 1)
        XCTAssertEqual(snap.buckets[0].id, "minimax.weekly")
        XCTAssertEqual(snap.buckets[0].usedPercent, 25.0, accuracy: 0.01)
        XCTAssertEqual(snap.buckets[0].rawWindowSeconds, 7 * 86_400)
    }

    func testMiniMaxServiceUsageHourBucketIsFiveHours() throws {
        let json = """
        {
          "data": {
            "base_resp": {"status_code": 0},
            "services": [
              {
                "service_type": "coding",
                "window_type": "hourly",
                "usage": 25,
                "limit": 100,
                "reset_in_seconds": 3600
              }
            ]
          }
        }
        """
        let snap = try MiniMaxResponseParser.parse(data: Data(json.utf8), now: now)
        XCTAssertEqual(snap.buckets[0].title, "5 Hours")
        XCTAssertEqual(snap.buckets[0].shortLabel, "5 Hours")
        XCTAssertEqual(snap.buckets[0].rawWindowSeconds, 5 * 3600)
    }

    func testMiniMaxModelRemainNamesMatchTokenPlanDashboard() throws {
        let json = """
        {
          "model_remains": [
            {"current_interval_total_count": 19000, "current_interval_usage_count": 0, "model_name": "speech-hd", "display_name": "语音合成 · HD（高保真）"},
            {"current_interval_total_count": 3, "current_interval_usage_count": 0, "model_name": "minimax-hailuo-2.3-fast-6s-768p", "display_name": "视频生成 · 高速版（768P / 6s）"},
            {"current_interval_total_count": 3, "current_interval_usage_count": 0, "model_name": "minimax-hailuo-2.3-6s-768p", "display_name": "视频生成 · 标准版（768P / 6s）"},
            {"current_interval_total_count": 7, "current_interval_usage_count": 0, "model_name": "music-2.5", "display_name": "音乐生成 · v2.5"},
            {"current_interval_total_count": 100, "current_interval_usage_count": 0, "model_name": "music-2.6", "display_name": "音乐生成 · v2.6"},
            {"current_interval_total_count": 100, "current_interval_usage_count": 0, "model_name": "music-cover", "display_name": "音乐翻唱"},
            {"current_interval_total_count": 100, "current_interval_usage_count": 0, "model_name": "lyrics-generation", "display_name": "歌词生成"},
            {"current_interval_total_count": 200, "current_interval_usage_count": 0, "model_name": "image-01", "display_name": "图像生成"},
            {"current_interval_total_count": 450, "current_interval_usage_count": 0, "model_name": "coding-plan-vlm", "display_name": "图片理解"},
            {"current_interval_total_count": 450, "current_interval_usage_count": 0, "model_name": "coding-plan-search", "display_name": "网络搜索"}
          ],
          "base_resp": {"status_code": 0}
        }
        """
        let snap = try MiniMaxResponseParser.parse(data: Data(json.utf8), now: now)
        XCTAssertEqual(
            snap.buckets.map(\.title),
            [
                "Text to Speech HD",
                "Video Generation Fast",
                "Video Generation Standard",
                "Music Generation v2.5",
                "Music Generation v2.6",
                "Music Cover",
                "Lyrics Generation",
                "Image Generation",
                "Image Understanding",
                "Web Search"
            ]
        )
    }
}
