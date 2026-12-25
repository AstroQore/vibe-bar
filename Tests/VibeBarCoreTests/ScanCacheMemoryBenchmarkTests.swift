import Darwin
import Foundation
import XCTest
@testable import VibeBarCore

/// Run with Scripts/benchmark_scan_cache.sh. Ordinary test runs skip the large fixture.
final class ScanCacheMemoryBenchmarkTests: XCTestCase {
    func testSyntheticCodexScan() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["VIBEBAR_SCAN_BENCHMARK_HOME"] != nil, "opt-in benchmark")
        let path = try XCTUnwrap(env["VIBEBAR_SCAN_BENCHMARK_HOME"])
        let home = URL(fileURLWithPath: path)
        let files = try XCTUnwrap(Int(env["VIBEBAR_SCAN_BENCHMARK_FILES"] ?? "20000"))
        let requests = try XCTUnwrap(Int(env["VIBEBAR_SCAN_BENCHMARK_REQUESTS"] ?? "100"))
        XCTAssertTrue((1...25_000).contains(files) && (1...200).contains(requests))
        guard (1...25_000).contains(files), (1...200).contains(requests), files * requests <= 2_000_000 else {
            XCTFail("The fixture must fit the benchmark disk budget")
            return
        }
        let resume = env["VIBEBAR_SCAN_BENCHMARK_REUSE_INPUT"] == "1"
        let now = Date(timeIntervalSince1970: 1_762_339_200)
        let source = home.appendingPathComponent(".codex/sessions")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let header = #"{"type":"session_meta","payload":{"id":"synthetic-benchmark-session","cwd":"/Users/example/project","originator":"codex_cli_rs"}}"# + "\n"
        let line = #"{"timestamp":"2025-11-05T06:00:00.000Z","type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{"input_tokens":1000,"cached_input_tokens":100,"output_tokens":100}}}}"# + "\n"
        let data = Data((header + String(repeating: line, count: requests)).utf8)
        if !resume {
            for index in 0..<files {
                try data.write(to: source.appendingPathComponent("\(index).jsonl"))
            }
        }
        try reportMemory("start")
        for pass in resume ? ["restart"] : ["full", "incremental"] {
            if pass == "incremental" {
                let handle = try FileHandle(forWritingTo: source.appendingPathComponent("0.jsonl"))
                try handle.seekToEnd()
                try handle.write(contentsOf: Data(line.utf8))
                try handle.close()
            }
            let start = ContinuousClock.now
            let snapshot = await CostUsageScanner.scan(tool: .codex, homeDirectory: path, now: now)
            print("scan-cache benchmark \(pass) elapsed=\(start.duration(to: .now))")
            try reportMemory(pass)
            let value = try XCTUnwrap(snapshot)
            let expected = files * requests + (pass == "full" ? 0 : 1)
            XCTAssertEqual(value.allTimeRequests, expected)
            XCTAssertEqual(value.allTimeTokens, expected * 1100)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(value).write(to: home.appendingPathComponent("\(pass).json"))
        }
    }

    private func reportMemory(_ phase: String) throws {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        XCTAssertEqual(result, KERN_SUCCESS)
        print("scan-cache benchmark \(phase) phys_footprint=\(info.phys_footprint) peak=\(info.ledger_phys_footprint_peak) bytes")
    }
}
