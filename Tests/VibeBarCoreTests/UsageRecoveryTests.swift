import Foundation
import SQLite3
import XCTest
@testable import VibeBarCore

final class UsageRecoveryTests: XCTestCase {
    func testOnlyInheritedUnsupportedSpeedFallsBackToUnknown() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent(".codex/sessions")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let time = Date().ISO8601Format()
        let file = dir.appendingPathComponent("one.jsonl")
        let log = """
        {"type":"turn_context","payload":{"model":"gpt-6-luna","service_tier":"ultrafast"}}
        {"type":"token_usage_record","timestamp":"\(time)","payload":{"response_id":"one","usage":{"input_tokens":100,"output_tokens":1}}}
        {"type":"token_usage_record","timestamp":"\(time)","payload":{"response_id":"two","usage":{"input_tokens":200,"output_tokens":1,"service_tier":"ultrafast"}}}
        {"type":"token_usage_record","timestamp":"\(time)","payload":{"response_id":"three","usage":{"input_tokens":300,"output_tokens":1,"service_tier":"priority"}}}
        """
        try Data(log.utf8).write(to: file)
        try Data(log.utf8).write(to: dir.appendingPathComponent("copy.jsonl"))
        for _ in 0..<2 {
            let snapshot = await CostUsageScanner.scan(tool: .codex, homeDirectory: root.path)
            XCTAssertEqual(snapshot?.allTimeTokens, 603)
            let entry = try XCTUnwrap(CostUsageScanCache.load(homeDirectory: root.path, tool: .codex).entries.values.first)
            XCTAssertEqual(entry.events.map(\.serviceTier), [nil,"ultrafast","priority"])
            XCTAssertEqual(entry.rolloutVersion, CostUsageScanner.codexParserVersion)
        }
    }

    func testRepeatedDashboardOnTwoMacsIsOneWorkspaceDay() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try SyncDatabase(url: url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try SyncStore.prepareUsageIndex(db)
        let owners: Set<String> = ["a", "b"]
        for id in owners {
            try db.run("INSERT INTO usage_cost_coverage VALUES (?,X'01')", [.text(id)])
            try db.run("INSERT INTO usage_token_coverage VALUES (?,X'01')", [.text(id)])
            try db.run("INSERT INTO usage_cost_days VALUES (?,X'02','grok','2026-12-12',0,100,50,NULL,'')", [.text(id)])
            try db.run("INSERT INTO usage_token_days VALUES (?,X'03','grok','2026-12-12',100,0)", [.text(id)])
            var data = DeviceSyncLocalCost(revision: 1, snapshots: [:])
            data.dashboard = [.init(workspace: String(repeating: "a", count: 64), day: "2026-12-12",
                                    product: "Grok Build", tokens: 620, chargedMicros: 0),
                              .init(workspace: String(repeating: "a", count: 64), day: "2026-12-12",
                                    product: "Grok Bot", tokens: 200, chargedMicros: 0)]
            let wire = SyncCostAuthority.records(data, calendar: .current, now: Date(timeIntervalSince1970: 1_800_000_000))
            XCTAssertEqual(wire.count, 2)
            for (index, row) in wire.enumerated() {
                try SyncCostAuthority.index(try XCTUnwrap(row.payload),
                    binding: [.text(id),.bytes(Data([UInt8(index + 5)]))], db: db)
            }
        }
        let table = SyncCostAuthority.table(owners, excludingEarly: [], schema: "")
        let summary = try db.all("SELECT sum(tokens),sum(micros) FROM \(table)")
        XCTAssertEqual(summary[0][0].int, 820)
        XCTAssertEqual(summary[0][1].int, 100)
        let tokens = SyncTokenAuthority.table(owners, excludingEarly: [], schema: "")
        XCTAssertEqual(try db.all("SELECT sum(tokens) FROM \(tokens)")[0][0].int, 820)
    }

    func testLegacyCursorDoubleImportRequiresMatchingSeries() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let db = try SyncDatabase(url: url, flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try SyncStore.prepareUsageIndex(db)
        for (id, multiple) in [("a", 1), ("b", 2)] {
            try db.run("INSERT INTO usage_cost_coverage VALUES (?,X'01')", [.text(id)])
            for day in 1...7 {
                let n = Int64(multiple * day)
                try db.run("INSERT INTO usage_cost_days VALUES (?,?,'cursor',?,0,?,?,NULL,'')",
                           [.text(id), .bytes(Data([UInt8(day)])), .text("2026-01-0\(day)"), .int(n), .int(10*n)])
            }
        }
        let table = SyncCostAuthority.table(["a","b"], excludingEarly: [], schema: "")
        XCTAssertEqual(try db.all("SELECT SUM(tokens) FROM \(table)")[0][0].int, 28)
        try db.run("UPDATE usage_cost_days SET micros=99 WHERE device='b' AND tokens=2")
        XCTAssertEqual(try db.all("SELECT SUM(tokens) FROM \(table)")[0][0].int, 56)
    }

    func testLargeFlightFrameAndMissingUptime() throws {
        let group = #"{"group":{"id":"a","name":"APIs","display_aggregated_uptime":true,"components":[{"component_id":"c"}]},"rates":[{"component_id":"c","uptime":"99.94"},{"status_page_component_group_id":"a","uptime":"99.37"}]}"#
        let text = "0:" + String(repeating: "x", count: 500_000) + "\n1:" + group + "\n"
        let frame = String(decoding: try JSONSerialization.data(withJSONObject: [1, text]), as: UTF8.self)
        let parsed = ServiceStatusClient.openAIHistory(html: "<script>self.__next_f.push(\(frame))</script>", now: Date())
        XCTAssertEqual(parsed.members["c"], "a")
        XCTAssertEqual(parsed.groups.first?.publishedUptime, 99.37)
        XCTAssertEqual(parsed.rates["c"], 99.94)
        XCTAssertNil(parsed.rates["absent"])
        XCTAssertTrue(ServiceStatusClient.openAIHistory(html: "blocked", now: Date()).groups.isEmpty)
    }

    func testOfficialStatusSamplesWhenProvided() throws {
        guard let path = ProcessInfo.processInfo.environment["VIBEBAR_STATUS_FIXTURES"] else { return }
        func sample(_ name: String) throws -> String {
            try String(contentsOfFile: path + "/" + name, encoding: .utf8)
        }
        let now = try XCTUnwrap(ServiceStatusClient.flexibleDate(from: "2026-12-14T19:00:00Z"))
        let oa = ServiceStatusClient.openAIHistory(html: try sample("oa"), now: now)
        print("PROBE OpenAI", oa.groups.map { ($0.name,$0.publishedUptime) },oa.members.count,oa.rates.count,oa.impacts.count)
        XCTAssertEqual(oa.members.count, 36)
        XCTAssertEqual(oa.groups.count, 5)
        XCTAssertEqual(oa.groups.first { $0.name == "ChatGPT" }?.publishedUptime, 99.33)
        XCTAssertFalse(oa.impacts.isEmpty)
        let base = ServiceStatusSnapshot(tool: .claude, indicator: .none, description: "", updatedAt: now,
                                         groups: [], components: [], recentIncidents: [])
        let ac = try JSONDecoder().decode(ServiceStatusClient.ClaudeAvailability.self, from: Data(sample("ac").utf8))
        let status = try XCTUnwrap(ac.project(base, days: 90))
        print("PROBE Claude",status.groups.map(\.name),status.components.map { $0.recentDays.count })
        XCTAssertEqual(status.components.count, 7)
        XCTAssertEqual(Set(status.components.map(\.id)).count, 7)
        let xs = try ServiceStatusClient.parseUnifiedXAI(sample("xf"), dayCount: 90, now: now)
        print("PROBE xAI",xs.groups.map(\.name),xs.components.count,xs.recentIncidents.count)
        XCTAssertTrue(xs.groups.contains { $0.name == "Grok Bot" })
        XCTAssertEqual(Set(xs.recentIncidents.map(\.id)).count, 4)
        XCTAssertTrue(xs.components.allSatisfy { $0.uptimePercent == nil })
    }

    func testGrokHostCountsOnlyDistinctTurnsAndNeverAppliesBulkLongContext() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let now = Date()
        for id in ["original", "copy"] {
            let root = home.appendingPathComponent(".grok/agent-host/sessions/" + id)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let data = #"{"sessionId":"\#(id)","session":{"totalTokens":99999999},"turns":[{"turnId":"turn-one","endedAt":"\#(now.ISO8601Format())","modelUsage":{"grok-4.7":{"modelCalls":10,"inputTokens":300000,"cachedReadTokens":200000,"outputTokens":40,"reasoningTokens":30}}}]}"#
            try Data(data.utf8).write(to: root.appendingPathComponent("usage.json"))
        }
        for _ in 0..<2 {
            let value = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, now: now)
            let result = try XCTUnwrap(value)
            XCTAssertEqual(result.allTimeTokens, 300040)
            let p = try XCTUnwrap(CostPricingContext().grokEntry(for: "grok-4.7"))
            XCTAssertEqual(result.allTimeCostUSD, 100000 * p.input + 200000 * (p.cacheRead ?? p.input) + 40 * p.output, accuracy: 1e-7)
        }
    }
}
