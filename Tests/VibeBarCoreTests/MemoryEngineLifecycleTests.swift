import XCTest
@testable import VibeBarCore

/// The app's engine bookkeeping (`MemoryEngineLifecycle`) and the vault
/// watcher. `MemoryController` only performs what the lifecycle decides, so
/// the races the review found are pinned here as state-machine steps.
final class MemoryEngineLifecycleTests: XCTestCase {
    private let candidate = MemoryVaultCandidate(id: "a1b2c3d4e5f60718", path: "/Users/example/Vault", lastOpened: nil, isOpen: true)
    private let other = MemoryVaultCandidate(id: "0718a1b2c3d4e5f6", path: "/Users/example/Other", lastOpened: nil, isOpen: false)
    private var binding: MemoryVaultBindingSettings { MemoryVaultBindingSettings(vaultID: candidate.id, path: candidate.path) }
    private var ready: MemoryBindingState { .ready(candidate, MemoryVaultConfig()) }

    private func started(_ lifecycle: inout MemoryEngineLifecycle) -> UInt64 {
        guard case let .start(_, generation) = lifecycle.adopt(ready, current: .unbound).action else {
            XCTFail("expected a start")
            return 0
        }
        return generation
    }

    // D10: a stale evaluation is not adopted after an unbind.
    func testOnlyTheLatestEvaluationForTheCurrentBindingIsAdopted() {
        var lifecycle = MemoryEngineLifecycle()
        let bound = lifecycle.beginEvaluation(of: binding)
        XCTAssertTrue(lifecycle.accepts(evaluation: bound, currentBinding: binding))
        // The user unbinds before the slow classify lands.
        XCTAssertFalse(lifecycle.accepts(evaluation: bound, currentBinding: nil), "the binding changed under it")
        let unbound = lifecycle.beginEvaluation(of: nil)
        XCTAssertFalse(lifecycle.accepts(evaluation: bound, currentBinding: binding), "a newer evaluation replaced it")
        XCTAssertTrue(lifecycle.accepts(evaluation: unbound, currentBinding: nil))
    }

    // D11: a failed open is retried by the next evaluation.
    func testFailedOpenIsRetried() {
        var lifecycle = MemoryEngineLifecycle()
        let first = started(&lifecycle)
        XCTAssertEqual(lifecycle.vaultID, candidate.id)
        lifecycle.openFailed(generation: first)
        XCTAssertNil(lifecycle.vaultID)
        guard case let .start(retried, second) = lifecycle.adopt(ready, current: ready).action else {
            return XCTFail("a failed open must be retried")
        }
        XCTAssertEqual(retried, candidate)
        XCTAssertNotEqual(first, second)
        // A late failure of the first attempt does not undo the second.
        lifecycle.openFailed(generation: first)
        XCTAssertEqual(lifecycle.vaultID, candidate.id)
        XCTAssertTrue(lifecycle.opened(generation: second))
    }

    // D12: unbind then rebind the same vault: the first open is stale.
    func testRebindingTheSameVaultDropsTheEarlierOpen() {
        var lifecycle = MemoryEngineLifecycle()
        let first = started(&lifecycle)
        XCTAssertEqual(lifecycle.adopt(.unbound, current: ready).action, .stop)
        let second = started(&lifecycle)
        XCTAssertFalse(lifecycle.opened(generation: first), "the open from before the unbind must not install")
        XCTAssertTrue(lifecycle.opened(generation: second))
        XCTAssertFalse(lifecycle.opened(generation: second), "one open installs one engine")
        // Switching vaults drops the engine too.
        guard case let .start(next, _) = lifecycle.adopt(.ready(other, MemoryVaultConfig()), current: ready).action else {
            return XCTFail("a different vault starts a new engine")
        }
        XCTAssertEqual(next, other)
        XCTAssertFalse(lifecycle.hasEngine)
    }

    // D13: a paused binding keeps the engine and watcher; only a pass may
    // make it ready again.
    func testPausedBindingKeepsTheEngineAndWaitsForAPass() {
        var lifecycle = MemoryEngineLifecycle()
        let generation = started(&lifecycle)
        XCTAssertTrue(lifecycle.opened(generation: generation))
        let paused = MemoryBindingState.needsMigration(candidate, reason: "_system/memory.json could not be read")

        let onAppear = lifecycle.adopt(paused, current: paused)
        XCTAssertEqual(onAppear.action, .none, "opening the Memory page must not tear the paused engine down")
        XCTAssertEqual(onAppear.state, paused)
        XCTAssertTrue(lifecycle.hasEngine)
        XCTAssertTrue(lifecycle.isCurrent(generation))

        let fixed = lifecycle.adopt(ready, current: paused)
        XCTAssertEqual(fixed.action, .reconcile, "the marker looks fixed: run a pass")
        XCTAssertEqual(fixed.state, paused, "still paused until that pass reloads the config")
        XCTAssertEqual(lifecycle.adopt(.initialisable(candidate), current: paused).action, .none)
        XCTAssertEqual(lifecycle.adopt(ready, current: ready).state, ready)
        XCTAssertTrue(lifecycle.isCurrent(generation))

        XCTAssertEqual(lifecycle.adopt(.missing(vaultID: candidate.id, path: candidate.path, reason: .pathMissing), current: paused).action, .stop)
        XCTAssertFalse(lifecycle.hasEngine)
    }

    // D14: the indexing flag follows the current engine's passes only.
    func testIndexingFlagCountsCurrentPassesOnly() {
        var lifecycle = MemoryEngineLifecycle()
        XCTAssertNil(lifecycle.beginIndexing(), "no engine, no pass")
        let first = started(&lifecycle)
        XCTAssertTrue(lifecycle.opened(generation: first))
        let running = lifecycle.beginIndexing()!
        let coalesced = lifecycle.beginIndexing()!
        XCTAssertTrue(lifecycle.isIndexing)
        // The second call returned `deferred` at once; the first goes on.
        XCTAssertTrue(lifecycle.finishIndexing(generation: coalesced))
        XCTAssertTrue(lifecycle.isIndexing, "a coalesced pass does not clear the flag")
        XCTAssertTrue(lifecycle.finishIndexing(generation: running))
        XCTAssertFalse(lifecycle.isIndexing)

        // A pass from an engine that was replaced changes nothing.
        let stale = lifecycle.beginIndexing()!
        XCTAssertEqual(lifecycle.adopt(.unbound, current: ready).action, .stop)
        let second = started(&lifecycle)
        XCTAssertTrue(lifecycle.opened(generation: second))
        _ = lifecycle.beginIndexing()
        XCTAssertFalse(lifecycle.finishIndexing(generation: stale))
        XCTAssertTrue(lifecycle.isIndexing, "the old pass must not hide the current one")
    }

    /// Self-check behind D14: a rebuild asked for while a pass runs must not
    /// swap the database under it.
    func testRebuildDuringARunningPassIsDeferredToThatPass() async throws {
        let vault = try MemoryTestVault()
        for n in 0..<40 {
            try vault.write("notes/n\(n).md", MemoryTestVault.note(id: MemoryTestVault.ulid(n + 1), title: "N\(n)", body: "rebuildable item-\(n)\n"))
        }
        let hold = HoldFlag()
        let engine = try MemoryEngine(configuration: MemoryEngineConfiguration(
            vaultID: vault.vaultID, vaultRoot: vault.root, sidecarDirectory: vault.sidecar, deviceID: vault.deviceID,
            now: { MemoryTestVault.fixedNow },
            pressure: MemoryPressureProbe { hold.isHeld },
            batchSize: 8
        ))
        let pass = Task { await engine.reconcile() }
        try await Task.sleep(nanoseconds: 300_000_000)
        let rebuild = await engine.rebuildIndex()
        XCTAssertTrue(rebuild.deferred, "the running pass takes the rebuild")
        hold.release()
        let report = await pass.value
        XCTAssertFalse(report.cancelled)
        let count = await engine.noteCount()
        XCTAssertEqual(count, 40)
        let hit = await engine.search(MemorySearchRequest(query: "item-39"))
        XCTAssertEqual(hit.items.first?.id, MemoryTestVault.ulid(40))
    }

    // D15: the watcher reports changes, and nothing after stop().
    func testWatcherReportsChangesAndNothingAfterStop() throws {
        let vault = try MemoryTestVault()
        let counter = Counter()
        let fired = expectation(description: "change reported")
        fired.assertForOverFulfill = false
        let watcher = MemoryVaultWatcher(root: vault.root, debounce: 0.1) {
            counter.increment()
            fired.fulfill()
        }
        watcher.start()
        // FSEvents needs a moment before it reports.
        Thread.sleep(forTimeInterval: 0.3)
        try vault.write("notes/a.md", "a")
        wait(for: [fired], timeout: 10)

        watcher.stop()
        let afterStop = counter.value
        try vault.write("notes/b.md", "b")
        try vault.write(".obsidian/workspace.md", "ignored")
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertEqual(counter.value, afterStop, "no change is reported after stop()")
        XCTAssertFalse(watcher.isRelevant(vault.root.resolvingSymlinksInPath().path + "/.obsidian/workspace.json"))
    }

    /// Start, change, stop and release in a tight loop: a callback or a
    /// debounced change in flight must never reach a released watcher. Before
    /// the fix this was a use-after-free that crashed only sometimes; the
    /// ownership is now structural (the stream retains its relay, and stop()
    /// waits on the callback queue), and this loop exercises it.
    func testWatcherSurvivesRapidStartStopAndRelease() throws {
        let vault = try MemoryTestVault()
        let counter = Counter()
        for n in 0..<40 {
            var watcher: MemoryVaultWatcher? = MemoryVaultWatcher(root: vault.root, debounce: 0.01) { counter.increment() }
            watcher?.start()
            try vault.write("notes/r\(n).md", "r")
            if n % 2 == 0 { Thread.sleep(forTimeInterval: 0.02) }
            if n % 3 == 0 { watcher?.stop() }
            watcher = nil
        }
        Thread.sleep(forTimeInterval: 0.5)
        let settled = counter.value
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(counter.value, settled, "released watchers stay silent")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.lock(); count += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
}

private final class HoldFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var held = true
    var isHeld: Bool { lock.lock(); defer { lock.unlock() }; return held }
    func release() { lock.lock(); held = false; lock.unlock() }
}
