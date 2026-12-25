import Foundation
import XCTest
@testable import VibeBarCore

final class QuotaCapacityProtocolTests: XCTestCase {
    private func vectors() throws -> [SyncJSONKey: SyncJSON] {
        let url = try XCTUnwrap(Bundle.module.url(
            forResource: "quota-window-estimates", withExtension: "json", subdirectory: "device-sync-v2"
        ))
        return try XCTUnwrap(SyncJSON.decode(Data(contentsOf: url))["cases"]?.dictionary)
    }

    func testWindowEstimateDecodingVectors() throws {
        let cases = try vectors().filter { $0.value["category"]?.text == "Decoding" }
        XCTAssertEqual(cases.count, 9)
        for (name, vector) in cases {
            let payload = try XCTUnwrap(vector["records"]?.dictionary?.values.first)
            let account = try XCTUnwrap(payload["accounts"]?.items?.first)
            let bucket = try XCTUnwrap(account["buckets"]?.items?.first)
            let expected = vector["expected"]?["snapshot"]?["accounts"]?.items?.first?["buckets"]?.items?.first
            let decoded = SyncQuotaWindowEstimate(bucket["window_estimate"], ppm: bucket["used_ppm"]?.number,
                reset: bucket["reset_at"]?.number, duration: bucket["window_seconds"]?.number,
                portable: payload["presentation"] != nil && account["device_local"] != .bool(true),
                now: try XCTUnwrap(vector["now"]?.number))
            XCTAssertEqual(decoded?.wire, expected?["window_estimate"], name.text)
        }
    }

    func testWindowEstimateMergingVectors() throws {
        let cases = try vectors().filter { $0.value["category"]?.text == "Merging" }
        XCTAssertEqual(cases.count, 12)
        for (name, vector) in cases {
            let records = try XCTUnwrap(vector["records"]?.dictionary)
            let now = try XCTUnwrap(vector["now"]?.number)
            let clock = Date(timeIntervalSince1970: TimeInterval(now))
            let quota = SyncViewerPayloads.quotaSnapshot(
                Dictionary(uniqueKeysWithValues: records.map { ($0.key.text, [$0.value]) }),
                now: now
            )
            let read = try XCTUnwrap(quota.accounts.first?.buckets.first, name.text)
            let expected = try XCTUnwrap(vector["expected"]?["rows"]?.items?.first?["buckets"]?.items?.first)
            let estimates = try XCTUnwrap(expected["estimates"]?.items)
            XCTAssertEqual(read.windowEstimates.count, estimates.count, name.text)
            for (actual, expected) in zip(read.windowEstimates, estimates) {
                XCTAssertEqual(actual.device, expected["owner"]?.text, name.text)
                XCTAssertEqual(actual.value.wire, expected["value"], name.text)
                XCTAssertEqual(actual.isCurrent(at: clock), expected["current"]?.boolean, name.text)
            }
            XCTAssertEqual(read.chosenWindowEstimate(at: clock)?.device, expected["chosen_estimate"]?["owner"]?.text, name.text)
            XCTAssertEqual(read.chosenWindowEstimate(at: clock)?.value.wire, expected["chosen_estimate"]?["value"], name.text)
        }
    }

    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let tag = "portable"
    private let provider = "codex"

    private func receipt(_ offset: Int64, _ tag: String? = "portable") -> SyncQuotaReceipt {
        .init(receivedAt: Int64(start.timeIntervalSince1970) + offset, accounts: tag.map { [provider: $0] } ?? [:])
    }

    private func sources(_ history: [String: [SyncQuotaReceipt]], writerMatch: Bool = true) -> QuotaCapacitySources {
        let quota = AccountQuota(accountId: "synthetic", tool: .codex, buckets: [], queriedAt: start)
        return .init(reading: .init(quota), provider: provider, tag: tag,
                     fullDevices: ["full", "other"], receipts: history,
                     writerDevices: ["writer"], writersMatchCurrentAccounts: writerMatch)
    }

    func testMatchingReceiptMustBeHeldByCountedStartOrBeforeFirstUsage() {
        let first = Int64(start.timeIntervalSince1970) + 10
        for offset: Int64 in [-1, 0, 9] {
            let result = sources(["full": [receipt(offset)]]).selection(for: ["full": first], countedFrom: start)
            XCTAssertEqual(result.devices, .devices(["full"]))
        }
        for offset: Int64 in [10, 11] {
            let result = sources(["full": [receipt(offset)]]).selection(for: ["full": first], countedFrom: start)
            XCTAssertEqual(result.devices, .local)
        }
    }

    func testAnyAmbiguousVersionOrContributorForcesDeviceBasis() {
        let first = Int64(start.timeIntervalSince1970) + 10
        for tag in ["other", "", nil] {
            let restored = sources(["full": [receipt(-1), receipt(3, tag), receipt(4)]])
            XCTAssertEqual(restored.selection(for: ["full": first], countedFrom: start).devices, .local)
        }
        let matched = sources(["full": [receipt(-1)]])
        XCTAssertEqual(matched.selection(for: ["full": first, "other": first], countedFrom: start).devices, .local)
        XCTAssertEqual(matched.selection(for: ["full": first], countedFrom: start).devices, .devices(["full"]))
    }

    func testCapacityAttributionUsesTheBoundReadingID() {
        var reading = AccountQuota(accountId: "synthetic", tool: .codex, buckets: [], queriedAt: start)
        reading.readingID = UUID()
        let selection = DeviceSyncQuotaSelection().bindingCapacitySources([
            reading.accountId: .init(reading: .init(reading), provider: provider, tag: tag,
                fullDevices: [], receipts: [:], writerDevices: [], writersMatchCurrentAccounts: false)
        ])
        XCTAssertNotNil(selection.capacitySources(for: reading))
        reading.readingID = UUID()
        XCTAssertNil(selection.capacitySources(for: reading))
    }

    func testWriterNeedsEveryFullRecordAndMarksItsContribution() {
        let first = Int64(start.timeIntervalSince1970) + 10
        let usage = ["full": first, "writer": first]
        let matched = sources(["full": [receipt(-1)]])
        XCTAssertEqual(matched.selection(for: usage, countedFrom: start).writers, ["writer"])
        let unknown = sources(["full": [receipt(-1)]], writerMatch: false)
        XCTAssertEqual(unknown.selection(for: usage, countedFrom: start).devices, .local)
        XCTAssertTrue(unknown.selection(for: usage, countedFrom: start).writers.isEmpty)
    }
}
