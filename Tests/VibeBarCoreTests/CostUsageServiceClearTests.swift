import Combine
import XCTest
@testable import VibeBarCore

@MainActor
final class CostUsageServiceClearTests: XCTestCase {
    func testConfirmedClearWaitsForRefreshAndRemovesItsWrites() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarCostClear-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        let cache = CostSnapshotCache(directory: base.appendingPathComponent("cost_snapshots"))
        let snapshot = CostSnapshot.empty(tool: .gemini)
        await cache.save(snapshot)
        let service = CostUsageService(homeDirectory: home.path, initialSnapshots: [.gemini: snapshot])

        let clearQueued = expectation(description: "Clear requested while refresh owns the stores")
        let observation = service.$isClearingLocalCostData.filter { $0 }.first().sink { _ in
            clearQueued.fulfill()
        }
        defer { observation.cancel() }
        var clear: Task<Bool, Never>?
        await service.withCostRefresh {
            clear = Task { await service.clearLocalCostData() }
            await fulfillment(of: [clearQueued], timeout: 5)
            // A refresh can still persist a snapshot after the user confirmed.
            await cache.save(snapshot)
            let duringRefresh = await cache.load(tool: .gemini)
            XCTAssertNotNil(duringRefresh)
            XCTAssertTrue(service.isRefreshing)
        }

        let result = await clear?.value
        XCTAssertEqual(result, true)
        let onDisk = await cache.load(tool: .gemini)
        XCTAssertNil(onDisk)
        XCTAssertNil(service.snapshot(for: .gemini))
        XCTAssertFalse(service.isClearingLocalCostData)
        XCTAssertFalse(service.isRefreshing)
    }

    func testClearReportsFailureAndPreservesWitnessUntilRetrySucceeds() async throws {
        let fileManager = FileManager.default
        let home = fileManager.temporaryDirectory
            .appendingPathComponent("VibeBarCostClearFailure-\(UUID().uuidString)", isDirectory: true)
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        let snapshots = base.appendingPathComponent("cost_snapshots", isDirectory: true)
        let cache = CostSnapshotCache(directory: snapshots)
        let snapshot = CostSnapshot.empty(tool: .gemini)
        await cache.save(snapshot)
        let witness = base.appendingPathComponent("scan-cache-\(ToolType.gemini.rawValue).seen")
        try Data().write(to: witness)
        defer {
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: snapshots.path)
            try? fileManager.removeItem(at: home)
        }
        try fileManager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: snapshots.path)
        let service = CostUsageService(homeDirectory: home.path, initialSnapshots: [.gemini: snapshot])

        let failed = await service.clearLocalCostData()
        XCTAssertFalse(failed)
        XCTAssertTrue(fileManager.fileExists(atPath: witness.path))
        XCTAssertFalse(service.isRefreshing)

        try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: snapshots.path)
        let retried = await service.clearLocalCostData()
        XCTAssertTrue(retried)
        XCTAssertFalse(fileManager.fileExists(atPath: witness.path))
    }
}
