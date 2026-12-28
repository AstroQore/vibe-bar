import Foundation
import XCTest
@testable import VibeBarCore

final class UsageHistoryIssueTests: XCTestCase {
    @MainActor
    func testCardAndMCPOutcomesIncludeZeroAndEmpty() async throws {
        let now = Date(timeIntervalSince1970: Double(UPF.now))
        let service = CostUsageService(homeDirectory: "/synthetic", initialSnapshots: [:])
        let zero = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: UPF.day)
        let expired = UsageSummaryDay(scope: "group", subject: nil, tool: .codex, day: UPF.day, final: "unavailable")
        let cases: [(AdoptedUsage, UsageHistoryIssue?)] = [
            (.init(digest: "pending", days: [zero], states: [], hidden: [UPF.macA]), .waitingForRepublication),
            (.init(digest: "expired", days: [expired], states: []), .expired),
            (.init(digest: "lost", days: [zero], states: [], unrecoverableThrough: UPF.day), .unrecoverable),
            (.init(digest: "recovery", days: [], states: [], status: .recoveryRequired), .unrecoverable),
            (.init(digest: "zero", days: [zero], states: []), nil),
            (.init(digest: "empty", days: [], states: []), nil)
        ]
        for (adoption, expected) in cases {
            service.setRemoteSnapshots([:], contribution: adoption.contribution(now: now, calendar: .current), excluding: [])
            XCTAssertFalse(service.overviewUsesLocalOnly(hasPicker: false, selectedLocal: true, tools: [.codex]))
            XCTAssertTrue(service.overviewUsesLocalOnly(hasPicker: true, selectedLocal: true, tools: [.codex]))
            XCTAssertEqual(service.historyIssue(for: [.codex]), expected)
            XCTAssertEqual(service.historyIssue(for: [.codex, .claude]), expected)
            if expected == .expired { XCTAssertNil(service.historyIssue(for: [.claude])) }
            for period in [CostTimeframe.all, .week] {
                let history = await service.deviceScopedHistory(for: .codex, timeframe: period,
                                                               devices: .all, localID: UPF.macA, now: now)
                XCTAssertEqual(history.issue, expected)
                let dto = MCPCostHistoryDTO(timeframe: period.rawValue, history: history)
                let data = try JSONEncoder().encode(dto)
                let wire = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                XCTAssertEqual(wire["issue"] as? String, expected?.rawValue)
                if expected == nil { XCTAssertNil(wire["issue"]) }
                if adoption.digest == "zero" {
                    XCTAssertEqual(history.days.map(\.totalTokens), [0])
                } else { XCTAssertTrue(history.days.isEmpty) }
            }
        }
    }

    @MainActor
    func testTwoMacsMatchPublisherLabelsAtReaderMidnight() async throws {
        var west = Calendar(identifier: .gregorian)
        west.timeZone = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        var east = Calendar(identifier: .gregorian)
        east.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let instant = Date(timeIntervalSince1970: Double(UPF.at("2026-12-22T16:00:00Z")))
        // The same instant is Dec 22 on Mac A and exactly Dec 23 on Mac B.
        let input = UPF.input(devices: [.init(id: UPF.macA, kind: .full, timeZone: west.timeZone.identifier),
                                        .init(id: UPF.macB, kind: .full, timeZone: east.timeZone.identifier)],
            full: [UPF.macA: UPF.covered(tokens: 3, day: "2026-12-22"),
                   UPF.macB: UPF.covered(tokens: 7, day: "2026-12-23")])
        let result = try UsageProjection.run(input).get()
        let adoption = AdoptedUsage(digest: "zones", days: result.days, states: result.states)
        for (reader, now, today, yesterday) in [(west, instant, [3], [] as [Int]),
            (east, instant.addingTimeInterval(-1), [3], []), (east, instant, [7], [3]),
            (west, instant.addingTimeInterval(16 * 3600), [7], [3])] {
            let service = CostUsageService(homeDirectory: "/synthetic", initialSnapshots: [:])
            let contribution = adoption.contribution(now: now, calendar: reader)
            service.setRemoteSnapshots([:], contribution: contribution, excluding: [])
            XCTAssertEqual(contribution.publishedTotal?[.codex]?.todayTokens, today.first)
            for (period, expected) in [(CostTimeframe.today, today), (.yesterday, yesterday)] {
                let history = await service.deviceScopedHistory(for: .codex, timeframe: period, devices: .all,
                                                               localID: UPF.macA, now: now, calendar: reader)
                XCTAssertNil(history.issue)
                XCTAssertEqual(history.days.map(\.totalTokens), expected)
            }
        }
    }
}
