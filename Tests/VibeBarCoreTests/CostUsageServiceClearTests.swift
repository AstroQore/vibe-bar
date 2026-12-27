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

    func testDisablingPrivacySkipsQueuedEraseAndRefreshes() async throws {
        try await assertPrivacyDisableRefreshes(confirmClear: false)
    }

    func testDisablingPrivacyWaitsForConfirmedClearAndRefreshes() async throws {
        try await assertPrivacyDisableRefreshes(confirmClear: true)
    }

    private func assertPrivacyDisableRefreshes(confirmClear: Bool) async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarPrivacyClear-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        let cache = CostSnapshotCache(directory: base.appendingPathComponent("cost_snapshots"))
        let snapshot = CostSnapshot.empty(tool: .gemini)
        await cache.save(snapshot)

        try JSONEncoder().encode(AppSettings.default).write(to: base.appendingPathComponent("settings.json"))
        var settings = CostDataSettings.default
        let service = CostUsageService(
            homeDirectory: home.path, mockProvider: { true },
            costDataSettingsProvider: { settings }, initialSnapshots: [:]
        )
        let privacyClearQueued = expectation(description: "Privacy clear queued behind active refresh")
        let observation = service.$isClearingLocalCostData.filter { $0 }.first().sink { _ in
            privacyClearQueued.fulfill()
        }
        defer { observation.cancel() }
        let disableStarted = expectation(description: "Settings handler starts after disabling privacy")
        var privacyChange: Task<Void, Never>?
        var userClear: Task<Bool, Never>?
        var disable: Task<Void, Never>?
        var refreshCompleted = false

        await service.withCostRefresh {
            settings.privacyModeEnabled = true
            privacyChange = Task { await service.applyCostDataSettings() }
            await fulfillment(of: [privacyClearQueued], timeout: 5)

            if confirmClear {
                let clearStarted = expectation(description: "Confirmed clear joins the pending erase")
                userClear = Task {
                    clearStarted.fulfill()
                    return await service.clearLocalCostData()
                }
                await fulfillment(of: [clearStarted], timeout: 5)
            }

            settings.privacyModeEnabled = false
            disable = Task {
                disableStarted.fulfill()
                await service.applyCostDataSettings()
                await service.refreshAll()
                refreshCompleted = true
            }
            await fulfillment(of: [disableStarted], timeout: 5)
            XCTAssertFalse(refreshCompleted)
        }

        await privacyChange?.value
        await disable?.value
        if confirmClear {
            let cleared = await userClear?.value
            XCTAssertEqual(cleared, true)
        }
        let onDisk = await cache.load(tool: .gemini)
        XCTAssertEqual(onDisk != nil, !confirmClear)
        XCTAssertTrue(refreshCompleted)
        XCTAssertNotNil(service.snapshot(for: .gemini))
        XCTAssertNotNil(service.lastRefreshedAt)
        XCTAssertFalse(service.isRefreshing)
        XCTAssertFalse(service.isClearingLocalCostData)
    }

    func testSettingsReloadCannotRestoreSnapshotsAfterConfirmedClear() async throws {
        try await assertPendingSnapshotLoadDoesNotUndoClear { service in
            await service.applyCostDataSettings()
        }
    }

    func testLaunchHydrationCannotRestoreSnapshotsAfterConfirmedClear() async throws {
        try await assertPendingSnapshotLoadDoesNotUndoClear { service in
            await service.hydratePersistedSnapshots()
        }
    }

    private func assertPendingSnapshotLoadDoesNotUndoClear(
        _ reload: @escaping @MainActor (CostUsageService) async -> Void
    ) async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarCostReload-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        let cache = CostSnapshotCache(directory: base.appendingPathComponent("cost_snapshots"))
        let settings = CostDataSettings(retentionDays: 30)
        for tool in [ToolType.gemini, .cursor] {
            let snapshot = try XCTUnwrap(MockDataProvider.sampleCostSnapshot(for: tool, now: Date()))
            await cache.save(snapshot, retentionDays: settings.retentionDays)
        }

        try JSONEncoder().encode(AppSettings.default).write(to: base.appendingPathComponent("settings.json"))

        // Seed explicitly so the test starts exactly one load.
        let service = CostUsageService(
            homeDirectory: home.path, costDataSettingsProvider: { settings }, initialSnapshots: [:]
        )
        let readFinished = expectation(description: "Old snapshots read from disk")
        let (loadRelease, releaseLoad) = AsyncStream<Void>.makeStream()
        service.loadCachedSnapshots = { retentionDays in
            let cached = await cache.loadAll(retentionDays: retentionDays)
            XCTAssertEqual(Set(cached.keys), [.gemini, .cursor])
            readFinished.fulfill()
            var gate = loadRelease.makeAsyncIterator()
            _ = await gate.next()
            return cached
        }

        let pendingLoad = Task { await reload(service) }
        await fulfillment(of: [readFinished], timeout: 5)
        let cleared = await service.clearLocalCostData()
        XCTAssertTrue(cleared)
        let onDisk = await cache.loadAll(retentionDays: settings.retentionDays)
        XCTAssertTrue(onDisk.isEmpty)
        XCTAssertTrue(service.snapshots.isEmpty)

        releaseLoad.finish()
        await pendingLoad.value

        XCTAssertTrue(service.snapshots.isEmpty)
        XCTAssertNil(service.snapshot(for: .gemini))
        XCTAssertNil(service.snapshot(for: .cursor))
        XCTAssertNil(service.lastRefreshedAt)
        XCTAssertNil(service.deviceSyncLocalCost())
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
