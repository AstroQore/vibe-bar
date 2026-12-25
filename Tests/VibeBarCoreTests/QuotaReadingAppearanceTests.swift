import Foundation
import XCTest
@testable import VibeBarCore

final class QuotaReadingAppearanceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func resolve(age: TimeInterval?, needsAction: Bool = false) -> QuotaReadingAppearance {
        .resolve(
            lastSuccessAt: age.map { now.addingTimeInterval(-$0) },
            staleAfter: 600, needsAction: needsAction, now: now
        )
    }

    func testACurrentReadingIsDrawnUnchanged() {
        XCTAssertEqual(resolve(age: 0), .current)
        XCTAssertEqual(resolve(age: 599), .current)
    }

    func testTheThresholdMatchesTheFreshnessLine() {
        for age in [0, 599, 600, 601, 6_134_400] as [TimeInterval] {
            let line = QuotaFreshnessLabel.describe(
                lastSuccessAt: now.addingTimeInterval(-age), lastAttemptAt: now,
                errorMessage: nil, staleAfter: 600, now: now
            )
            XCTAssertEqual(resolve(age: age).isStale, line != nil, "age \(age)")
        }
    }

    func testAnOldReadingLosesItsStatusColourAndKeepsItsAge() {
        let old = resolve(age: 71 * 86_400)
        XCTAssertTrue(old.isStale)
        XCTAssertEqual(old.saturation, 0)
        XCTAssertGreaterThanOrEqual(old.opacity, 0.5, "The number has to stay readable.")
        XCTAssertLessThan(old.opacity, 1)
        XCTAssertEqual(old.note, L10n.Quota.Freshness.staleUpdatedAgo(age: L10n.Common.Duration.days(days: 71)))
    }

    func testAnAccountFailureKeepsItsDimmingAndIsNotDimmedTwice() {
        let recent = resolve(age: 10, needsAction: true)
        XCTAssertEqual(recent.opacity, 0.5)
        XCTAssertEqual(recent.saturation, 1)
        let old = resolve(age: 71 * 86_400, needsAction: true)
        XCTAssertEqual(old.opacity, 0.5)
        XCTAssertEqual(old.saturation, 0)
    }

    func testAnUnknownAgeOrAClockBehindTheFetchIsNotStale() {
        XCTAssertEqual(resolve(age: nil), .current)
        XCTAssertEqual(resolve(age: -3600), .current)
    }
}
