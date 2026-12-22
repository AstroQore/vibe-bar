import Foundation
import XCTest
@testable import VibeBarCore

/// A clock the test moves by hand, so the suspension backoff (15 s at least,
/// five minutes at most) passes in an instant.
private final class ManualSyncClock: @unchecked Sendable {
    private let lock = NSLock()
    private var elapsed: Duration = .seconds(1)

    func advance(_ by: Duration) { lock.withLock { elapsed += by } }

    var timing: SyncPollTiming {
        SyncPollTiming(now: { [self] in lock.withLock { elapsed } },
                       wallSeconds: { Int64(Date().timeIntervalSince1970) },
                       sleep: { _ in try await Task.sleep(for: .milliseconds(20)) },
                       jitter: { 1 }, slow: { false })
    }
}

final class DeviceSyncSuspensionTests: XCTestCase {
    func testSuspendedErrorIsItsOwnAnswerAndOtherForbiddenStaysForbidden() async throws {
        func answer(_ body: String) async -> SyncRelayError? {
            let client = SyncRelayClient(origin: try! SyncRelayOrigin("https://relay.example.com"), attempts: 1) { _ in
                .init(status: 403, body: Data(body.utf8))
            }
            do { _ = try await client.commits("00000000-0000-4000-8000-000000000001", token: Data(count: 32), bytes: Data()) }
            catch { return error as? SyncRelayError }
            return nil
        }
        let suspended = await answer(#"{"error":"workspace_suspended"}"#)
        let forbidden = await answer(#"{"error":"forbidden"}"#)
        let empty = await answer("")
        XCTAssertEqual(suspended, .workspaceSuspended)
        XCTAssertEqual(forbidden, .forbidden)
        XCTAssertEqual(empty, .forbidden)
        XCTAssertEqual(DeviceSyncFailure(SyncRelayError.workspaceSuspended), .suspended)
        XCTAssertEqual(DeviceSyncFailure(SyncRelayError.forbidden), .permissionDenied)
        XCTAssertEqual(DeviceSyncIssue(.suspended), .suspended)
        XCTAssertFalse(DeviceSyncIssue.suspended.needsAttention)
        XCTAssertEqual(DeviceSyncIssue.suspended.remedy, .none)
        XCTAssertEqual(DeviceSyncDevice.Status(.suspended, isLocal: true), .paused)
        XCTAssertEqual(DeviceSyncDevice.Status(.suspended, isLocal: false), .unheard)
    }

    func testSuspensionBacksOffToFiveMinutesAndHoldsTheSameAnswer() {
        var schedule = SyncRetrySchedule()
        var now = Duration.seconds(100)
        schedule.deferFailure(at: now, jitter: 1, error: .workspaceSuspended)
        XCTAssertEqual(schedule.restriction(at: now), .workspaceSuspended)
        XCTAssertEqual(schedule.wait(at: now), .seconds(15))
        for _ in 0..<12 {
            now += schedule.wait(at: now)
            schedule.deferFailure(at: now, jitter: 1, error: .workspaceSuspended)
        }
        XCTAssertEqual(schedule.wait(at: now), .seconds(300))
        now += .seconds(300)
        XCTAssertNil(schedule.restriction(at: now))
        schedule.recovered(at: now)
        XCTAssertEqual(schedule.wait(at: now), .zero)
    }

    func testSuspendedWorkspaceKeepsEverythingAndResumesThroughLoopbackRelay() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        defer { relay.kill() }
        let clock = ManualSyncClock()
        let firstVault = DeviceSyncTestVault()
        func engine(_ name: String, _ vault: DeviceSyncTestVault) -> DeviceSyncEngine {
            DeviceSyncEngine(store: SyncStore(homeDirectory: root.appendingPathComponent(name).path),
                             vault: SyncIdentityStore(backend: vault.backend), allowLoopback: true, attempts: 1,
                             timing: clock.timing)
        }
        let first = engine("first", firstVault)
        let second = engine("second", DeviceSyncTestVault())
        let draft = try await first.prepareBootstrap()
        try await first.bootstrap(draft, credential: relay.provision(draft), origin: relay.origin, recoverySaved: true)
        let code = try await first.announcePairing()
        let check = try await second.join(code: code, name: "Other")
        _ = try await first.approvePairing(code: code, matchingCheck: check)
        try await second.completeJoin()
        try await first.submit(collection: "usage", changes: [.init(identifier: "-/codex/2026-12-08T03/0", payload: usage(5))])
        _ = try await second.start()
        let firstMembership = await first.membership()
        let firstID = try XCTUnwrap(firstMembership?.device)
        try await waitUntil { try await second.visibleRecords(owner: firstID, collection: "usage").count == 1 }

        try await relay.setSuspended(true)
        // A write that meets the suspension stays in the outbox.
        do {
            try await first.submit(collection: "usage", changes: [.init(identifier: "-/codex/2026-12-08T03/0", payload: usage(9))])
            XCTFail("the suspended relay accepted a commit")
        } catch { XCTAssertEqual(error as? SyncRelayError, .workspaceSuspended) }
        let firstState = await first.snapshot.local
        XCTAssertEqual(firstState, .suspended)
        let pending = try await first.store.pending("usage")
        XCTAssertEqual(pending.count, 1)
        do { try await first.pull(); XCTFail("pull went through") }
        catch { XCTAssertEqual(error as? SyncRelayError, .workspaceSuspended) }
        // The running loop of the other device reaches the same state and keeps running.
        try await waitUntil { await second.snapshot.local == .suspended }
        // Nothing was forgotten: membership, keys, verified data.
        let membership = await first.membership()
        XCTAssertNotNil(membership)
        XCTAssertFalse(firstVault.accounts.isEmpty)
        let retained = try await second.visibleRecords(owner: firstID, collection: "usage")
        XCTAssertEqual(retained.count, 1)
        let rejected = try await first.store.metadata("rejected_until")
        XCTAssertNil(rejected)
        let restarted = try await first.start(automaticPull: false)
        XCTAssertEqual(restarted, .suspended, "a launch while suspended keeps the state, not an error")

        try await relay.setSuspended(false)
        clock.advance(.seconds(301))
        try await first.pull()
        let resumed = await first.snapshot.local
        XCTAssertNotEqual(resumed, .suspended)
        let drained = try await first.store.pending("usage")
        XCTAssertTrue(drained.isEmpty, "the held commit went out after the resume")
        try await waitUntil {
            let records = try await second.visibleRecords(owner: firstID, collection: "usage")
            let tokens = records.first?["events"]?.items?.first?["in"]?.number
            return await second.snapshot.local != .suspended && tokens == 9
        }
        await first.stop()
        await second.stop()
    }

    private func usage(_ amount: Int64) -> SyncJSON {
        .object(["schema": .int(1), "kind": .string("usage_hour"), "id": .string("-/codex/2026-12-08T03/0"),
                 "harness": .string("codex"), "hour": .string("2026-12-08T03:00:00Z"), "parser": .int(1), "via": .null,
                 "events": .array([.object(["id": .null, "t": .int(1_796_698_800), "m": .string("example"),
                     "s": .string("example-session"), "in": .int(amount), "out": .int(0),
                     "cr": .int(0), "cw": .int(0), "cw1h": .int(0)])])])
    }

    private func waitUntil(timeout: Duration = .seconds(20), _ condition: () async throws -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTFail("condition not met in time")
    }
}
