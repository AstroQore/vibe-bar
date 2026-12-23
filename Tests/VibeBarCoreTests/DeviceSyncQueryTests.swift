import Foundation
import SQLite3
import XCTest
@testable import VibeBarCore

final class DeviceSyncQueryTests: XCTestCase {
    private let local = "00000000-0000-4000-8000-000000000010"
    private let peer = "00000000-0000-4000-8000-000000000011"

    func testDisabledLedgerMatchesBaselineAndMeasuresHundredThousandRemoteRows() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let ledger = try UsageEventLedger(url: root.appendingPathComponent("local.sqlite3"))
        let remoteURL = root.appendingPathComponent("sync.sqlite3")
        let db = try SyncDatabase(url: remoteURL, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try db.exec(SyncStore.usageIndexSchema)
        let now = Date(timeIntervalSince1970: 1_796_787_600)
        let start = now.addingTimeInterval(-7 * 86_400)
        let filter = UsageQueryFilter(range: DateInterval(start: start, end: now))
        let ts = Int64(start.timeIntervalSince1970)
        let events = (0..<10_000).map { n in
            PricedUsageEvent(event: .init(date: start.addingTimeInterval(Double(n) * 43), model: "gpt-5",
                                         input: 15, output: 3, cache: 10, harness: .codex,
                                         projectPath: "/example/local"), costMicros: 12)
        }
        try await ledger.ingest(UsageEventFileBatch(tool: .codex, filePath: root.appendingPathComponent("synthetic.jsonl").path,
                                                   mtime: now, size: 1, events: events))
        let baseline = try await facts(ledger, filter: filter)
        let baselineTiming = try await benchmark(ledger, filter: filter)
        try db.exec("""
            WITH RECURSIVE positions(i) AS (VALUES(0) UNION ALL SELECT i+1 FROM positions WHERE i<99999)
            INSERT INTO usage_remote_events (
                device,record_key,wire_id,rank,parser,position,native_id,tool,harness,ts,day,model,project,
                fresh_input,output,cache_read,cache_creation,cache_1h,cost_micros,winner
            )
            SELECT '\(peer)',X'AA','test',0,1,i,printf('identity-%06d',i),'codex','codex',\(ts)+i*6,
                   strftime('%Y-%m-%d',\(ts)+i*6,'unixepoch','localtime'),'gpt-5','/example/remote',
                   2,1,3,0,0,12,1 FROM positions
            """)
        try SyncStore.rebuildUsageSlots(db, all: true)
        try await ledger.attachSyncedUsage(.init(url: remoteURL, localDevice: local, devices: [peer]), indexChanged: true)
        let combined = try await ledger.summary(filter)
        XCTAssertEqual(combined.requests, baseline.summary.requests + 100_000)
        var remote = filter
        remote.devices = .devices([peer])
        let remoteOnly = try await ledger.summary(remote)
        XCTAssertEqual(remoteOnly.realTotalTokens, 600_000)
        XCTAssertEqual(remoteOnly.costMicros, 1_200_000)
        let dashboard = try await ledger.dashboardFacts(remote)
        XCTAssertEqual(dashboard.slots.reduce(0) { $0 + $1.requests }, remoteOnly.requests)
        XCTAssertEqual(dashboard.slots.reduce(0) { $0 + $1.tokens.total }, remoteOnly.realTotalTokens)
        var partial = remote
        partial.range = DateInterval(start: start.addingTimeInterval(33), end: now.addingTimeInterval(-4_081))
        let partialSummary = try await ledger.summary(partial)
        let partialDashboard = try await ledger.dashboardFacts(partial)
        XCTAssertEqual(partialDashboard.slots.reduce(0) { $0 + $1.requests }, partialSummary.requests)

        let page1 = try await ledger.requestPage(filter, pageSize: 100)
        let page2 = try await ledger.requestPage(filter, after: page1.nextCursor, pageSize: 100, includeTotal: false)
        XCTAssertTrue(Set(page1.rows.map(\.id)).isDisjoint(with: page2.rows.map(\.id)))
        XCTAssertTrue(page1.rows.allSatisfy { $0.deviceID == peer || $0.deviceID == local })
        let timing = try await benchmark(ledger, filter: filter)
        for name in baselineTiming.keys.sorted() {
            print(String(format: "Device sync query %@: %.2f ms local; %.2f ms with 100k remote rows",
                         name, baselineTiming[name] ?? 0, timing[name] ?? 0))
        }

        try await ledger.attachSyncedUsage(nil)
        let disabled = try await facts(ledger, filter: filter)
        XCTAssertEqual(disabled, baseline)
        let disabledRemote = try await ledger.summary(remote)
        XCTAssertEqual(disabledRemote, .empty)
    }

    /// While this Mac publishes, the request log reads its own rows from the
    /// synchronized index, which carries no timing. They still show the
    /// duration and first token this Mac measured; a peer's rows show none.
    func testOwnPublishedRowsKeepTheirLocalTiming() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let remoteURL = root.appendingPathComponent("sync.sqlite3")
        let db = try SyncDatabase(url: remoteURL, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try SyncStore.prepareUsageIndex(db)
        let start = Date(timeIntervalSince1970: 1_767_225_600)
        let completed = start.addingTimeInterval(3_600)
        let ledger = try UsageEventLedger(url: root.appendingPathComponent("local.sqlite3"),
                                          timeZone: TimeZone(secondsFromGMT: 0)!)
        let event = PricedUsageEvent(event: .init(date: completed, model: "model-a", input: 15, output: 400, cache: 5,
                                                  harness: .codex, requestStartedAt: completed.addingTimeInterval(-10),
                                                  firstBlockAt: completed.addingTimeInterval(-8), completedAt: completed),
                                     costMicros: 60)
        try await ledger.ingest(UsageEventFileBatch(tool: .codex, filePath: root.appendingPathComponent("synthetic.jsonl").path,
                                                   mtime: completed, size: 1, events: [event]))
        let alone = try await ledger.requestPage(UsageQueryFilter(range: DateInterval(start: start, duration: 86_400)),
                                                 after: nil, pageSize: 10, includeTotal: false)
        let measured = try XCTUnwrap(alone.rows.first)
        XCTAssertEqual(measured.durationMs, 10_000)
        XCTAssertEqual(measured.firstTokenMs, 2_000)

        try db.run("""
            INSERT INTO usage_remote_events (
                device,record_key,wire_id,rank,parser,position,tool,harness,ts,day,model,
                fresh_input,output,cache_read,cache_creation,cache_1h,cost_micros,winner
            ) VALUES
              (?,X'A1','own',0,1,0,'codex','codex',?,'2026-01-01','model-a',?,?,?,?,0,60,1),
              (?,X'A2','peer',0,1,0,'codex','codex',?,'2026-01-01','model-a',?,?,?,?,0,60,1)
            """, [.text(local), .int(Int64(completed.timeIntervalSince1970)), .int(measured.freshInput), .int(measured.output),
                  .int(measured.cacheRead), .int(measured.cacheCreation),
                  .text(peer), .int(Int64(completed.timeIntervalSince1970)), .int(measured.freshInput), .int(measured.output),
                  .int(measured.cacheRead), .int(measured.cacheCreation)])
        try await ledger.attachSyncedUsage(.init(url: remoteURL, localDevice: local, devices: [peer], published: true))
        let page = try await ledger.requestPage(UsageQueryFilter(range: DateInterval(start: start, duration: 86_400)),
                                                after: nil, pageSize: 10, includeTotal: false)
        XCTAssertEqual(page.rows.count, 2)
        let own = try XCTUnwrap(page.rows.first { $0.deviceID == local })
        XCTAssertEqual(own.durationMs, 10_000)
        XCTAssertEqual(own.firstTokenMs, 2_000)
        XCTAssertNotNil(own.outputTokensPerSecond)
        let other = try XCTUnwrap(page.rows.first { $0.deviceID == peer })
        XCTAssertNil(other.durationMs)
        XCTAssertNil(other.firstTokenMs)

        // The speed figures take this Mac's samples too, once.
        let facts = try await ledger.dashboardFacts(UsageQueryFilter(range: DateInterval(start: start, duration: 86_400)))
        XCTAssertEqual(facts.speedSamples.count, 1)

        // A second local request that the same published row could be: the
        // row cannot be told apart from its twin and shows no timing.
        let twin = PricedUsageEvent(event: .init(date: completed, model: "model-a", input: 15, output: 400, cache: 5,
                                                 harness: .codex, projectPath: "/example/twin",
                                                 requestStartedAt: completed.addingTimeInterval(-30),
                                                 firstBlockAt: completed.addingTimeInterval(-20), completedAt: completed),
                                    costMicros: 60)
        try await ledger.ingest(UsageEventFileBatch(tool: .codex, filePath: root.appendingPathComponent("twin.jsonl").path,
                                                   mtime: completed, size: 1, events: [twin]))
        let ambiguous = try await ledger.requestPage(UsageQueryFilter(range: DateInterval(start: start, duration: 86_400)),
                                                     after: nil, pageSize: 10, includeTotal: false)
        XCTAssertNil(try XCTUnwrap(ambiguous.rows.first { $0.deviceID == local }).durationMs)
    }

    func testToolSnapshotSubtractsTokenSplitAndArchiveBasisAcrossHarnesses() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let remoteURL = root.appendingPathComponent("sync.sqlite3")
        let db = try SyncDatabase(url: remoteURL, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try SyncStore.prepareUsageIndex(db)
        let day = "2026-01-01"
        let start = Date(timeIntervalSince1970: 1_767_225_600)
        try db.run("""
            INSERT INTO usage_legacy VALUES (?,X'A0',?,'codex','codex','unknown',0,100,0,0,0,250,0,0,1)
            """, [.text(peer), .text(day)])
        try db.run("""
            INSERT INTO usage_remote_events (
                device,record_key,wire_id,rank,parser,position,tool,harness,ts,day,model,
                fresh_input,output,cache_read,cache_creation,cache_1h,cost_micros,winner,source_day,basis_cost
            ) VALUES
              (?,X'A1','first',0,1,0,'codex','codex',1767229200,?,'model-a',10,20,5,10,0,60,1,?,40),
              (?,X'A2','other',0,1,0,'codex','chatgptWork',1767232800,?,'model-b',8,9,4,4,0,100,1,?,80)
            """, [.text(peer), .text(day), .text(day), .text(peer), .text(day), .text(day)])

        let ledger = try UsageEventLedger(url: root.appendingPathComponent("local.sqlite3"),
                                          timeZone: TimeZone(secondsFromGMT: 0)!)
        var attachment = SyncUsageAttachment(url: remoteURL, localDevice: local, devices: [peer], published: true)
        try await ledger.attachSyncedUsage(attachment)
        let filter = UsageQueryFilter(range: DateInterval(start: start, duration: 86_400))
        let combined = try await ledger.summary(filter)
        XCTAssertEqual(combined.requests, 2)
        XCTAssertEqual(combined.realTotalTokens, 100)
        XCTAssertEqual(combined.costMicros, 290)

        attachment.excludedLegacyDevices.insert(peer)
        try await ledger.attachSyncedUsage(attachment)
        let detail = try await ledger.summary(filter)
        XCTAssertEqual(detail.realTotalTokens, 70)
        XCTAssertEqual(detail.costMicros, 160)
    }

    func testCursorCostDaysDeduplicateEachAccountAndHandleUnknownHistory() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("sync.sqlite3")
        let db = try SyncDatabase(url: url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try SyncStore.prepareUsageIndex(db)
        let day = "2026-01-01"
        let date = Date(timeIntervalSince1970: 1_767_225_600)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let third = "00000000-0000-4000-8000-000000000012"
        for id in [local, peer, third] {
            try db.run("INSERT INTO usage_cost_coverage VALUES (?,X'AA')", [.text(id)])
        }
        func record(_ device: String, _ account: String, tokens: Int, price: Double) throws {
            var builder = RemoteCostSnapshotBuilder(tool: .cursor, now: date, calendar: calendar)
            builder.add(occurredAt: date, model: nil, tokens: tokens, costUSD: price, requestCount: 0, dailyOnly: true)
            var snapshot = builder.snapshot(sourceCount: 1)
            if !account.isEmpty { snapshot.cursorAccountDays = [account: snapshot.dailyHistory] }
            let source = DeviceSyncLocalCost(revision: 1, snapshots: [.cursor: snapshot])
            let wire = try XCTUnwrap(SyncCostAuthority.records(source, calendar: calendar, now: date).first?.payload)
            XCTAssertEqual(wire["day"]?.text, day)
            try SyncCostAuthority.index(wire, binding: [.text(device), .bytes(Data(account.utf8))], db: db)
        }
        try record(local, "acct-a", tokens: 500, price: 6)
        try record(peer, "acct-a", tokens: 550, price: 5)
        try record(peer, "acct-b", tokens: 250, price: 3)
        try record(third, "", tokens: 600, price: 8)

        let scope = SyncUsageAttachment(url: url, localDevice: local, devices: [peer, third],
                                        published: true, authoritative: true)
        let knownWins = try SyncCostAuthority.contribution(db, scope: scope, calendar: calendar, now: date)
        XCTAssertEqual(knownWins.publishedTotal?[.cursor]?.allTimeCostUSD, 9)
        XCTAssertEqual(knownWins.publishedTotal?[.cursor]?.allTimeTokens, 750)
        XCTAssertEqual(knownWins.snapshots[peer]?[.cursor]?.allTimeCostUSD, 8)

        try db.run("UPDATE usage_cost_days SET micros=10000000 WHERE device=?", [.text(third)])
        let fallbackWins = try SyncCostAuthority.contribution(db, scope: scope, calendar: calendar, now: date)
        XCTAssertEqual(fallbackWins.publishedTotal?[.cursor]?.allTimeCostUSD, 10)
        XCTAssertEqual(fallbackWins.publishedTotal?[.cursor]?.allTimeTokens, 600)
    }

    private struct Facts: Equatable {
        let summary: UsageSummaryMetrics
        let trend: UsageTrendSeries
        let harnesses: [UsageHarnessStat]
        let models: [UsageModelStat]
        let projects: [UsageProjectStat]
        let requests: UsageRequestPage
        let heatmap: [UsageLedgerDashboardFacts.SlotRow]
    }

    private func facts(_ ledger: UsageEventLedger, filter: UsageQueryFilter) async throws -> Facts {
        try await Facts(summary: ledger.summary(filter), trend: ledger.trend(filter, bucket: .day),
                        harnesses: ledger.harnessStats(filter), models: ledger.modelStats(filter),
                        projects: ledger.projectStats(filter), requests: ledger.requestPage(filter, pageSize: 100),
                        heatmap: ledger.dashboardFacts(filter).slots.sorted { $0.start < $1.start })
    }

    private func benchmark(_ ledger: UsageEventLedger, filter: UsageQueryFilter) async throws -> [String: Double] {
        var values: [String: [Double]] = [:]
        for _ in 0..<3 {
            values["summary", default: []].append(try await time { _ = try await ledger.summary(filter) })
            values["trend", default: []].append(try await time { _ = try await ledger.trend(filter, bucket: .day) })
            values["harnesses", default: []].append(try await time { _ = try await ledger.harnessStats(filter) })
            values["models", default: []].append(try await time { _ = try await ledger.modelStats(filter) })
            values["projects", default: []].append(try await time { _ = try await ledger.projectStats(filter) })
            values["requests + count", default: []].append(try await time { _ = try await ledger.requestPage(filter, pageSize: 100) })
            values["dashboard / heatmap", default: []].append(try await time { _ = try await ledger.dashboardFacts(filter) })
        }
        return values.mapValues { $0.sorted()[1] }
    }

    private func time(_ body: () async throws -> Void) async throws -> Double {
        let clock = ContinuousClock()
        let began = clock.now
        try await body()
        let elapsed = began.duration(to: clock.now).components
        return Double(elapsed.seconds) * 1000 + Double(elapsed.attoseconds) / 1e15
    }
}
