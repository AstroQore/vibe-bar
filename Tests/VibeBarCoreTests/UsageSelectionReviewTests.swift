import Foundation
import Synchronization
import XCTest
@testable import VibeBarCore

final class UsageSelectionReviewTests: XCTestCase {
    private let devices = UsageDeviceSelection.devices([UPF.w1, UPF.w2])
    private let now = Date(timeIntervalSince1970: Double(UPF.now))

    private func fixture(_ store: SyncStore) async throws -> AdoptedUsage {
        var adoption = AdoptedUsage(digest: "initial", days: [], states: [])
        let input = UPF.input(devices: [UPF.writer(UPF.w1), UPF.writer(UPF.w2)],
            writers: [UPF.w1: [UPF.event(UPF.w1, id: "one", t: UPF.now - 86400, tokens: 11, cost: 3)]])
        adoption.selection = .init(input: input, mark: try await store.usageSummaryReadMark(),
            local: .init(usageGeneration: nil, legacyGeneration: nil, retentionStart: nil, devices: [:]))
        return adoption
    }

    @MainActor
    func testHistoryFailureAndGenerationRace() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root)
        let good = try await fixture(store)
        var stale = good
        let started = expectation(description: "uncached read at new index head")
        stale.selection?.reopen = {
            started.fulfill()
            throw UsageAuthoritySnapshotError.changing
        }
        let service = CostUsageService(homeDirectory: root.path, initialSnapshots: [:])
        service.setRemoteSnapshots([:], contribution: stale.contribution(now: now, calendar: .current), excluding: [])
        let pending = Task { await service.deviceScopedHistory(for: .codex, timeframe: .week,
            devices: devices, localID: nil, now: now) }
        await fulfillment(of: [started], timeout: 2)
        var next = AdoptedUsage(digest: "next", days: [], states: [])
        next.selection = good.selection
        service.setRemoteSnapshots([:], contribution: next.contribution(now: now, calendar: .current), excluding: [])
        let result = await pending.value
        XCTAssertEqual(result.days.map(\.totalTokens), [11])
        var failed = try await fixture(store)
        failed.selection?.reopen = { throw UsageAuthoritySnapshotError.closed }
        service.setRemoteSnapshots([:], contribution: failed.contribution(now: now, calendar: .current), excluding: [])
        let history = await service.deviceScopedHistory(for: .codex, timeframe: .all, devices: devices, localID: nil, now: now)
        XCTAssertEqual(history.issue, .unavailable)
    }

    func testDashboardDoesNotMemoizeFailedRead() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("SelectionRetry")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = SyncStore(directory: root.appendingPathComponent("sync"))
        try SyncStore.prepareUsageIndex(try await store.db())
        var adoption = try await fixture(store)
        let attempts = Mutex(0)
        adoption.selection?.stream = SelectionStream { consume in
            let n = attempts.withLock { $0 += 1; return $0 }
            if n == 1 { throw CancellationError() }
            try consume([UPF.event(UPF.w1, id: "one", t: UPF.now - 86400, tokens: 11, cost: 3)])
        }
        try await ledger.attachSyncedUsage(.init(url: await store.databaseURL, localDevice: UPF.macA,
            devices: [UPF.w1, UPF.w2], adopted: adoption, published: true, authoritative: true))
        let aggregator = UsageDashboardAggregator(ledger: ledger, sessions: nil, structures: nil, activity: nil)
        let query = UsageDashboardQuery(range: .week, interval: DateInterval(start: now.addingTimeInterval(-604800), end: now),
                                        devices: devices)
        let first = await aggregator.snapshot(query, now: now)
        XCTAssertNotNil(first.readIssue)
        let retry = await aggregator.snapshot(query, now: now)
        XCTAssertEqual(attempts.withLock { $0 }, 2)
        XCTAssertNil(retry.readIssue)
        XCTAssertEqual(retry.hero.tokens.total, 11)
    }

    /// No synced usage here: a scan landing while the page reads must not
    /// turn a good read into an error.
    func testLocalReadsSurviveConcurrentIngests() async throws {
        let (ledger, root) = try UsageLedgerFixtures.makeLedger("ConcurrentIngest")
        let now = self.now
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "/Users/example/.codex/sessions/base.jsonl"
        func ingest(_ index: Int) async throws {
            try await ledger.ingest(UsageLedgerFixtures.batch(
                path: index == 0 ? path : "/Users/example/.codex/sessions/s\(index).jsonl",
                events: [UsageLedgerFixtures.priced(UsageLedgerFixtures.event(
                    date: now.addingTimeInterval(-3600), input: 7, output: 0, messageId: "m\(index)", requestId: "r\(index)"
                ))]
            ))
        }
        try await ingest(0)
        let aggregator = UsageDashboardAggregator(ledger: ledger, sessions: nil, structures: nil, activity: nil)
        let query = UsageDashboardQuery(range: .week, interval: DateInterval(start: now.addingTimeInterval(-604800), end: now),
                                        project: "/Users/example/Code/none")
        var all = query
        all.project = nil
        var issues = 0
        var staleYears = 0
        for round in 1...200 {
            try await ingest(round)
            async let snapshot = aggregator.snapshot(query, now: now)
            async let written: Void = ingest(1_000 + round)
            async let year = aggregator.yearHeatmap(query, now: now)
            let read = await snapshot
            _ = try await (written, year)
            if read.readIssue != nil { issues += 1 }

            // Everything is written now: a year read during the write must not
            // have stayed behind as the current one.
            async let racing = aggregator.yearHeatmap(all, now: now)
            async let more: Void = ingest(2_000 + round)
            async let page = aggregator.snapshot(all, now: now)
            _ = try await (racing, more, page)
            let settled = await aggregator.yearHeatmap(all, now: now)
            if settled.total(.tokens) != Double(7 * (1 + 3 * round)) { staleYears += 1 }
        }
        XCTAssertEqual(issues, 0)
        XCTAssertEqual(staleYears, 0)
    }

    func testEligibilityMatchesLinearLookup() {
        for cost in [false, true] {
            for token in [false, true] {
                var rows = UPF.covered(cost: cost, token: token)
                rows.costDays += [UPF.cost("2026-12-21", tokens: 1, micros: 1, account: "gx-only"),
                                  UPF.cost(tokens: 1, micros: 1, account: "gx-duplicate")]
                let input = UPF.input(devices: [UPF.full(UPF.macA)], full: [UPF.macA: rows])
                let context = UsageProjectionContext(input)
                for owner in [UPF.macA, UPF.macB] {
                    for tool in [ToolType.codex, .claude] {
                        for day in [UPF.day, "2026-12-21", "2026-12-22"] {
                            let expectedCost = owner == UPF.macA && cost && rows.costDays.contains {
                                $0.tool == tool && $0.day == day && !$0.account.hasPrefix("gx-")
                            }
                            let expectedToken = owner == UPF.macA && token && rows.tokenDays.contains {
                                $0.tool == tool && $0.day == day
                            }
                            XCTAssertEqual(context.hasCostRow(owner, tool, day), expectedCost)
                            XCTAssertEqual(context.hasTokenRow(owner, tool, day), expectedToken)
                        }
                    }
                }
            }
        }
    }

    func testTwoScopesShareCacheWithoutBlockingHits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try await fixture(SyncStore(directory: root)).selection!
        let worker = UsageSelectionWorker.shared
        _ = try await worker.rows(source, subjects: [UPF.w1])
        var slow = source
        let started = expectation(description: "slow scope started")
        slow.stream = SelectionStream { _ in
            started.fulfill()
            Thread.sleep(forTimeInterval: 0.35)
        }
        let other = Task { [slow] in try await worker.rows(slow, subjects: [UPF.w2]) }
        await fulfillment(of: [started], timeout: 2)
        let begin = ContinuousClock.now
        _ = try await worker.rows(source, subjects: [UPF.w1])
        XCTAssertLessThan(begin.duration(to: .now), .milliseconds(150))
        _ = try await other.value
        XCTAssertEqual(source.cache.calculations.withLock { $0 }, 2)
    }
}
