import XCTest
@testable import VibeBarCore

/// The Sessions list's periodic re-ask: rows whose numbers move while
/// nothing in the list does (a recent Claude session whose agents write, a
/// partial fold) are offered to the request queue again on a timer, and the
/// timer stops with the page. Every path and id is made up.
@MainActor
final class SessionListingRecheckTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_777_000_000)

    private func summary(_ provider: SessionProvider, _ name: String, activeAgo: TimeInterval) -> SessionSummary {
        SessionSummary(provider: provider, sessionID: name, lastActiveAt: now.addingTimeInterval(-activeAgo),
                       sourcePath: "/Users/example/.claude/projects/-Users-example-project/\(name).jsonl", sizeBytes: 4_096)
    }

    private func incompleteListing() -> SessionStructureListing {
        var stats = SessionStats()
        stats.subagentFoldSignature = ClaudeSubagentUsage.incompleteSignature
        return SessionStructureListing(stats: stats, firstPromptPreview: nil)
    }

    func testUnchangedRecentClaudeRowIsAskedAgainOnTheNextTick() {
        let recent = summary(.claude, "recent", activeAgo: 60)
        let idle = summary(.codex, "idle", activeAgo: 7 * 3_600)
        let partial = summary(.claude, "partial", activeAgo: 7 * 3_600)
        var requests = SessionListingRequests()
        XCTAssertTrue(requests.enqueue([recent, idle, partial], atFront: true, now: now))
        _ = requests.takeBatch(limit: 10)
        // The partial row's answer was a lower bound: forgotten once answered.
        requests.forget([partial.sourcePath])
        requests.finishBatch()

        let listings = [partial.sourcePath: incompleteListing()]
        let due = SessionListingRequests.recheckCandidates([recent, idle, partial], listings: listings, now: now.addingTimeInterval(61))
        XCTAssertEqual(due.map(\.sessionID), ["recent", "partial"])
        // The same rows, the same sizes: let through again.
        XCTAssertTrue(requests.enqueue(due, atFront: false, now: now.addingTimeInterval(61)))
        XCTAssertEqual(requests.queue.map(\.sessionID), ["recent", "partial"])

        // Within the interval a recent row is not asked about twice.
        _ = requests.takeBatch(limit: 10)
        requests.finishBatch()
        XCTAssertFalse(requests.enqueue([recent], atFront: false, now: now.addingTimeInterval(90)))
        XCTAssertTrue(SessionListingRequests.recheckCandidates([idle], listings: [:], now: now).isEmpty)
    }

    func testTimerReasksUnchangedRowsAndStopsWithThePage() async throws {
        let recheck = SessionListingRecheck()
        let row = summary(.claude, "recent", activeAgo: 0)
        var offered: [[SessionSummary]] = []
        recheck.start(every: .milliseconds(20), candidates: { [row] }, enqueue: { offered.append($0) })
        XCTAssertTrue(recheck.isRunning)
        let deadline = Date().addingTimeInterval(5)
        while offered.count < 2, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertGreaterThanOrEqual(offered.count, 2, "nothing changed, and the row is offered again")
        XCTAssertEqual(offered.first?.map(\.sessionID), ["recent"])

        recheck.stop()
        XCTAssertFalse(recheck.isRunning)
        let stopped = offered.count
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(offered.count, stopped, "a stopped page asks nothing")
    }

    func testTickWithoutCandidatesDoesNothing() async throws {
        let recheck = SessionListingRecheck()
        var looked = 0
        var offered = 0
        recheck.start(every: .milliseconds(15), candidates: { looked += 1; return [] }, enqueue: { _ in offered += 1 })
        let deadline = Date().addingTimeInterval(5)
        while looked < 3, Date() < deadline { try await Task.sleep(for: .milliseconds(10)) }
        recheck.stop()
        XCTAssertGreaterThanOrEqual(looked, 3)
        XCTAssertEqual(offered, 0)
    }
}
