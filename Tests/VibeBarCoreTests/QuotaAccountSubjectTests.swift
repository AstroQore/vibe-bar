import Foundation
import XCTest
@testable import VibeBarCore

final class QuotaSubjectTestVault: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: Data] = [:]
    private var writes = 0
    var writeCount: Int { lock.withLock { writes } }
    var namedEntries: [String: Data] { lock.withLock { entries } }

    func store(beforeRead: @escaping @Sendable () throws -> Void = {},
               beforeWrite: @escaping @Sendable () throws -> Void = {}) -> QuotaAccountSubjectStore {
        .init(read: { [self] in
            let entries = namedEntries
            try beforeRead()
            return entries.map { .init(service: QuotaAccountSubjectStore.service, account: $0.key, data: $0.value) }
        }, write: { [self] id, data in
            try beforeWrite()
            lock.withLock { entries[id] = data; writes += 1 }
        }, delete: { [self] id in
            lock.withLock { entries[id] = nil }
        })
    }
}

@MainActor
final class QuotaAccountSubjectTests: XCTestCase {
    private let identity = AccountIdentity(id: "synthetic-antigravity", tool: .antigravity, source: .localProbe)
    private let scalar = Data(repeating: 7, count: 32)
    private let bucketID = "five_hour"

    private struct Adapter: QuotaAdapter {
        let snapshot: AccountQuota
        var tool: ToolType { snapshot.tool }
        func fetch(for account: AccountIdentity) async throws -> AccountQuota { snapshot }
    }

    private func service(_ home: URL, _ store: QuotaAccountSubjectStore, adapter: Adapter? = nil,
                         enabled: @escaping () -> Bool = { true }, timeout: Double = 10) -> QuotaService {
        let service = QuotaService(adapters: adapter.map { [$0.tool: $0] } ?? [:], mockProvider: { false },
                                   initialAccountIds: [identity.id], homeDirectory: home.path, subjectStore: store,
                                   persistQuotaSubjects: enabled, subjectLoadTimeout: timeout)
        addTeardownBlock { await service.finishPersistence() }
        return service
    }

    private func snapshot(_ email: String?, _ percent: Double, _ at: Date, reset: Date? = nil) -> AccountQuota {
        .init(accountId: identity.id, tool: identity.tool,
              buckets: [.init(id: bucketID, title: "Five hours", shortLabel: "5h", usedPercent: percent,
                              resetAt: reset ?? at.addingTimeInterval(18_000), rawWindowSeconds: 18_000)],
              email: email, queriedAt: at)
    }

    private func hash(_ local: DeviceSyncLocalQuota) -> String {
        SyncQuota.accountHash(local, scalar: scalar, device: "synthetic-device")
    }

    func testConfirmedRefillMovesProductCountingStartToFirstQueryTime() async throws {
        let home = try makeTemporaryVibeBarHome()
        let service = service(home, QuotaSubjectTestVault().store(), enabled: { false })
        let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 3_600)
        let reset = start.addingTimeInterval(9_000)
        let before = start.addingTimeInterval(1_200)
        let refill = start.addingTimeInterval(1_500)
        service.storeReading(snapshot(nil, 70, before, reset: reset), now: before)
        let restarted = start.addingTimeInterval(19_000)
        let candidate = service.storeReading(snapshot(nil, 0.3, refill, reset: restarted),
                                             now: refill.addingTimeInterval(2))
        await service.finishPersistence()
        let key = SubscriptionHistoryKey(accountId: candidate.accountId, bucketId: bucketID)
        XCTAssertEqual(service.observationsByAccountBucket[key]?.last?.sampledAt, refill.addingTimeInterval(2))
        XCTAssertFalse(service.historyByAccountBucket[key]?.contains(where: \.isCompleted) ?? true)

        let confirmation = refill.addingTimeInterval(300)
        let current = service.storeReading(snapshot(nil, 1, confirmation, reset: restarted), now: confirmation)
        await service.finishPersistence()
        let bucket = try XCTUnwrap(current.buckets.first)
        XCTAssertTrue(service.historyByAccountBucket[key]?.contains {
            $0.completedAt == refill.addingTimeInterval(2) && $0.creditRedemptionDate == nil
        } == true)
        let counting = service.capacityCountingStart(for: current, bucket: bucket, windowStart: start)
        XCTAssertEqual(counting, .from(refill, baselineUsedPercent: 0.3))
        XCTAssertEqual(QuotaProductLocalUsage.countingFrom(bucket: bucket, privacyMode: false,
            sharedWithOtherAccount: false, countingStart: counting), refill)
    }

    func testRestoresPortableReadingAndClearsVaultWithoutPuttingEmailInCache() async throws {
        let home = try makeTemporaryVibeBarHome()
        let vault = QuotaSubjectTestVault()
        let first = service(home, vault.store(), adapter: Adapter(snapshot: snapshot(" USER@example.com\n", 42, Date())))
        let reading = await first.refresh(identity)
        await first.finishPersistence()
        let local = first.localQuotaForSync(identity)
        XCTAssertEqual(local.portableEmail, "user@example.com")
        XCTAssertNotNil(reading.readingID)
        await first.finishPersistence()

        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        let file = VibeBarLocalStore.QuotaPaths(base: base).quotaDirectory
            .appendingPathComponent(QuotaCacheStore.cacheFileComponent(for: identity.id) + ".json")
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains("@"))
        XCTAssertEqual(QuotaCacheStore.load(accountId: identity.id, base: base)?.readingID, reading.readingID)

        let restarted = service(home, vault.store())
        await restarted.finishPersistence()
        XCTAssertTrue(restarted.quotaAccountSubjectsReady)
        let restored = restarted.localQuotaForSync(identity)
        XCTAssertNil(restored.snapshot?.email)
        XCTAssertEqual(hash(restored), hash(local))
        XCTAssertEqual(restored.trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [42])
        restarted.clear(accountId: identity.id)
        await restarted.finishPersistence()
        XCTAssertTrue(vault.namedEntries.isEmpty)
        XCTAssertNil(QuotaCacheStore.load(accountId: identity.id, base: base))
    }

    func testInterruptedCacheOrVaultWriteFallsBackToDeviceLocal() async throws {
        for cacheIsNewer in [true, false] {
            let home = try makeTemporaryVibeBarHome()
            let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
            let vault = QuotaSubjectTestVault()
            let first = service(home, vault.store())
            let old = first.storeReading(snapshot("old@example.com", 10, Date()))
            await first.finishPersistence()
            let newer = snapshot("new@example.com", 20, Date())
            if cacheIsNewer {
                var cached = newer
                cached.readingID = UUID()
                try QuotaCacheStore.save(cached, base: base)
            } else {
                first.storeReading(newer)
                await first.finishPersistence()
                try QuotaCacheStore.save(old, base: base)
            }

            let restarted = service(home, vault.store())
            await restarted.finishPersistence()
            let result = restarted.localQuotaForSync(identity)
            XCTAssertNil(SyncQuota.portableAccountFields(result))
            XCTAssertNil(result.trustedEvidence(for: bucketID))
        }
    }

    func testSamplingGapAndSwitchIsolateObservationsAndCompletedCycles() async throws {
        let home = try makeTemporaryVibeBarHome()
        let vault = QuotaSubjectTestVault()
        var quota = service(home, vault.store())
        await quota.finishPersistence()
        let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 300) * 300 - 3_000)
        let oldReset = start.addingTimeInterval(9_000)
        let reset = oldReset.addingTimeInterval(18_000)
        let a = "user@example.com"
        let b = "other@example.com"
        func record(_ email: String?, _ value: Double, slot: Int, resetAt: Date) async {
            let time = start.addingTimeInterval(Double(slot * 300) + 0.1234)
            quota.storeReading(snapshot(email, value, time, reset: resetAt), now: time)
            await quota.finishPersistence()
        }

        await record(a, 70, slot: 0, resetAt: oldReset)
        await record(a, 0, slot: 1, resetAt: reset)
        await record(a, 1, slot: 2, resetAt: reset)
        let aHash = hash(quota.localQuotaForSync(identity))
        await record(nil, 40, slot: 3, resetAt: reset)
        XCTAssertNil(SyncQuota.portableAccountFields(quota.localQuotaForSync(identity)))
        XCTAssertNil(quota.localQuotaForSync(identity).trustedEvidence(for: bucketID))

        // A CLI-only cache must restore the closed interval across restart.
        quota = service(home, vault.store())
        await quota.finishPersistence()
        XCTAssertNil(SyncQuota.portableAccountFields(quota.localQuotaForSync(identity)))
        await record(a, 65, slot: 4, resetAt: reset)
        await record(a, 0, slot: 5, resetAt: reset.addingTimeInterval(18_000))
        await record(a, 1, slot: 6, resetAt: reset.addingTimeInterval(18_000))
        let afterGap = quota.localQuotaForSync(identity)
        XCTAssertEqual(hash(afterGap), aHash)
        XCTAssertEqual(afterGap.evidence[bucketID]?.cycles.filter(\.isCompleted).count, 2)
        XCTAssertEqual(afterGap.trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [70, 0, 1, 65, 0, 1])
        XCTAssertEqual(afterGap.trustedEvidence(for: bucketID)?.cycles.filter(\.isCompleted).map(\.peakUsedPercent), [70])

        await record(b, 25, slot: 7, resetAt: reset.addingTimeInterval(18_000))
        let switched = quota.localQuotaForSync(identity)
        XCTAssertNotEqual(hash(switched), aHash)
        XCTAssertEqual(switched.trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [25])
        XCTAssertTrue(switched.trustedEvidence(for: bucketID)?.cycles.isEmpty == true)

        await record(a, 26, slot: 8, resetAt: reset.addingTimeInterval(18_000))
        let back = quota.localQuotaForSync(identity)
        XCTAssertEqual(hash(back), aHash)
        XCTAssertEqual(back.trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [26])
        XCTAssertTrue(back.trustedEvidence(for: bucketID)?.cycles.isEmpty == true)

        var replacement = try XCTUnwrap(back.snapshot?.buckets.first)
        replacement.usedPercent = 27
        quota.replaceBucket(replacement, for: identity.id, readingID: back.snapshot?.readingID)
        await quota.finishPersistence()
        let derived = quota.localQuotaForSync(identity)
        XCTAssertEqual(derived.snapshot?.readingID, back.snapshot?.readingID)
        XCTAssertEqual(hash(derived), aHash)
        XCTAssertEqual(derived.trustedIntervals, back.trustedIntervals)
        XCTAssertEqual(derived.trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [27])
        XCTAssertEqual(derived.trustedEvidence(for: bucketID)?.observations.map(\.sampledAt),
                       back.trustedEvidence(for: bucketID)?.observations.map(\.sampledAt))
    }

    func testRefillAndConfirmationBothHaveToBelongToTheTrustedInterval() async throws {
        for untrustedFirst in [true, false] {
            let quota = service(try makeTemporaryVibeBarHome(), QuotaSubjectTestVault().store())
            await quota.finishPersistence()
            let start = Date().addingTimeInterval(-1_200)
            let refill = start.addingTimeInterval(300)
            let confirmation = start.addingTimeInterval(600)
            let restored = start.addingTimeInterval(900)
            let reset = start.addingTimeInterval(18_000)
            let nextReset = reset.addingTimeInterval(18_000)
            let email = "user@example.com"
            quota.storeReading(snapshot(email, 70, start, reset: reset), now: start)
            await quota.finishPersistence()
            quota.storeReading(snapshot(untrustedFirst ? nil : email, 0, refill, reset: nextReset), now: refill)
            await quota.finishPersistence()
            quota.storeReading(snapshot(untrustedFirst ? email : nil, 1, confirmation, reset: nextReset), now: confirmation)
            await quota.finishPersistence()
            quota.storeReading(snapshot(email, 2, restored, reset: nextReset), now: restored)
            await quota.finishPersistence()

            let local = quota.localQuotaForSync(identity)
            XCTAssertEqual(local.evidence[bucketID]?.cycles.filter(\.isCompleted).count, 1)
            XCTAssertEqual(local.trustedEvidence(for: bucketID)?.cycles.filter(\.isCompleted).count, 0)
        }
    }

    func testPendingVaultLoadKeepsNewBindingAndOnlyMergesSameMailboxHistory() async throws {
        let start = Date().addingTimeInterval(-600)
        let later = start.addingTimeInterval(300)
        for email in ["old@example.com", "new@example.com"] {
            let home = try makeTemporaryVibeBarHome()
            let vault = QuotaSubjectTestVault()
            let first = service(home, vault.store())
            first.storeReading(snapshot("old@example.com", 10, start), now: start)
            await first.finishPersistence()

            let entered = expectation(description: "The vault read has captured the old binding")
            let unblock = DispatchSemaphore(value: 0)
            let restarted = service(home, vault.store(beforeRead: {
                entered.fulfill()
                _ = unblock.wait(timeout: .now() + 5)
            }))
            await fulfillment(of: [entered], timeout: 5)
            XCTAssertFalse(restarted.quotaAccountSubjectsReady)
            let reading = restarted.storeReading(snapshot(email, 20, later), now: later)
            XCTAssertNil(restarted.localQuotaForSync(identity).portableEmail)
            unblock.signal()
            await restarted.finishPersistence()
            let restored = restarted.localQuotaForSync(identity)
            XCTAssertTrue(restarted.quotaAccountSubjectsReady)
            XCTAssertEqual(restored.snapshot?.readingID, reading.readingID)
            XCTAssertEqual(restored.portableEmail, email)
            XCTAssertEqual(restored.trustedEvidence(for: bucketID)?.observations.map(\.usedPercent),
                           email == "old@example.com" ? [10, 20] : [20])
        }
    }

    func testLegacyCacheCanBeReadAndGeminiWebRemainsDeviceLocal() async throws {
        let home = try makeTemporaryVibeBarHome()
        let legacy = snapshot(nil, 42, Date())
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        try QuotaCacheStore.save(legacy, base: base)
        let quota = service(home, QuotaSubjectTestVault().store())
        await quota.finishPersistence()
        let cached = quota.localQuotaForSync(identity)
        XCTAssertEqual(cached.snapshot?.buckets, legacy.buckets)
        XCTAssertNil(cached.snapshot?.readingID)
        XCTAssertNil(SyncQuota.portableAccountFields(cached))

        let gemini = AccountIdentity(id: "synthetic-gemini", tool: .gemini, source: .webCookie)
        let reading = AccountQuota(accountId: gemini.id, tool: gemini.tool, buckets: legacy.buckets,
                                   email: "user@example.com")
        let vault = QuotaSubjectTestVault()
        let geminiService = service(try makeTemporaryVibeBarHome(), vault.store(), adapter: Adapter(snapshot: reading))
        let raw = await geminiService.refresh(gemini)
        XCTAssertNotNil(raw.readingID)
        XCTAssertNil(SyncQuota.portableAccountFields(geminiService.localQuotaForSync(gemini)))
        await geminiService.finishPersistence()
        XCTAssertTrue(vault.namedEntries.isEmpty)
    }

    func testOnlyMailboxChangesWriteVaultAndDisabledSyncWritesNeitherStore() async throws {
        let home = try makeTemporaryVibeBarHome()
        let vault = QuotaSubjectTestVault()
        var enabled = false
        let quota = service(home, vault.store(), enabled: { enabled })
        let paths = VibeBarLocalStore.QuotaPaths(base: VibeBarLocalStore.baseDirectory(homeDirectory: home.path))
        let start = Date().addingTimeInterval(-900)
        quota.storeReading(snapshot("user@example.com", 10, start), now: start)
        await quota.finishPersistence()
        XCTAssertEqual(vault.writeCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.quotaAccountReadingStateURL.path))

        enabled = true
        quota.quotaSubjectPersistenceChanged(enabled: true, accountIDs: [identity.id])
        let first = quota.storeReading(snapshot("user@example.com", 20, start.addingTimeInterval(300)),
                                      now: start.addingTimeInterval(300))
        await quota.finishPersistence()
        quota.storeReading(snapshot(" USER@example.com ", 30, start.addingTimeInterval(600)),
                           now: start.addingTimeInterval(600))
        await quota.finishPersistence()
        XCTAssertEqual(vault.writeCount, 1)
        XCTAssertEqual(quota.localQuotaForSync(identity).portableEmail, "user@example.com")
        let state = try String(contentsOf: paths.quotaAccountReadingStateURL, encoding: .utf8)
        XCTAssertFalse(state.contains("@"))
        XCTAssertFalse(state.contains(identity.id))
        XCTAssertEqual(Set(try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(vault.namedEntries[identity.id]))
            as? [String: Any]).keys), ["version", "email", "subjectID"])

        let patch = try XCTUnwrap(first.buckets.first)
        XCTAssertFalse(quota.replaceBucket(patch, for: identity.id, readingID: first.readingID))

        enabled = false
        quota.quotaSubjectPersistenceChanged(enabled: false, accountIDs: [identity.id])
        quota.storeReading(snapshot("other@example.com", 40, Date()))
        await quota.finishPersistence()
        XCTAssertEqual(vault.writeCount, 1)
        XCTAssertEqual(try String(contentsOf: paths.quotaAccountReadingStateURL, encoding: .utf8), state)
        enabled = true
        quota.quotaSubjectPersistenceChanged(enabled: true, accountIDs: [identity.id])
        XCTAssertNil(quota.localQuotaForSync(identity).portableEmail)
        quota.storeReading(snapshot("other@example.com", 50, Date()))
        await quota.finishPersistence()
        XCTAssertEqual(vault.writeCount, 2)
    }

    func testDisablingSyncInvalidatesCachedBindingEvenWithoutAnotherReading() async throws {
        let home = try makeTemporaryVibeBarHome()
        let vault = QuotaSubjectTestVault()
        var enabled = true
        let first = service(home, vault.store(), enabled: { enabled })
        first.storeReading(snapshot("user@example.com", 10, Date()))
        await first.finishPersistence()
        XCTAssertEqual(first.localQuotaForSync(identity).portableEmail, "user@example.com")
        enabled = false
        first.quotaSubjectPersistenceChanged(enabled: false, accountIDs: [identity.id])
        await first.finishPersistence()

        let restarted = service(home, vault.store())
        await restarted.finishPersistence()
        XCTAssertNil(restarted.localQuotaForSync(identity).portableEmail)
        XCTAssertEqual(vault.writeCount, 1)
    }

    func testStateWriteFailureSuppressesRealSamplesAndInvalidatesBinding() async throws {
        let home = try makeTemporaryVibeBarHome()
        let vault = QuotaSubjectTestVault()
        let quota = QuotaService(adapters: [:], mockProvider: { false }, initialAccountIds: [identity.id],
            homeDirectory: home.path, subjectStore: vault.store(), persistQuotaSubjects: { true },
            writeReadingState: { states, url, base in
                if states.values.contains(where: { $0.latestReadingID != $0.boundReadingID }) {
                    throw CocoaError(.fileWriteNoPermission)
                }
                try VibeBarLocalStore.writeJSON(states, to: url, base: base)
            })
        let start = Date().addingTimeInterval(-600)
        quota.storeReading(snapshot("user@example.com", 10, start), now: start)
        await quota.finishPersistence()
        let failed = quota.storeReading(snapshot(nil, 90, start.addingTimeInterval(300)), now: start.addingTimeInterval(300))
        await quota.finishPersistence()
        XCTAssertNil(quota.localQuotaForSync(identity).portableEmail)
        XCTAssertTrue(quota.replaceBucket(try XCTUnwrap(failed.buckets.first), for: identity.id, readingID: failed.readingID))
        await quota.finishPersistence()
        quota.storeReading(snapshot("user@example.com", 20, Date()))
        await quota.finishPersistence()
        let local = quota.localQuotaForSync(identity)
        XCTAssertEqual(local.evidence[bucketID]?.observations.map(\.usedPercent), [10, 20])
        XCTAssertFalse(local.evidence[bucketID]?.cycles.contains { $0.peakUsedPercent == 90 } ?? true)
        XCTAssertEqual(local.trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [20])
    }

    func testExistingLaneCanExtendFirstSubjectOnly() async throws {
        for existingLane in [true, false] {
            let home = try makeTemporaryVibeBarHome()
            let vault = QuotaSubjectTestVault()
            let start = Date().addingTimeInterval(-900)
            let paths = VibeBarLocalStore.QuotaPaths(base: VibeBarLocalStore.baseDirectory(homeDirectory: home.path))
            try VibeBarLocalStore.ensureDirectory(paths.base)
            let legacy = UsageFillTimelineStore(fileURL: paths.fillTimelineDatabaseURL)
            await legacy.observe(snapshot("user@example.com", 10, start), now: start)
            await legacy.close()

            let quota = service(home, vault.store())
            quota.storeReading(snapshot("user@example.com", 20, start.addingTimeInterval(300)),
                               now: start.addingTimeInterval(300))
            await quota.finishPersistence()
            var checks = 0
            await quota.resolveQuotaSubjectContinuity { _, email in
                checks += 1
                return existingLane && email == "user@example.com"
            }
            XCTAssertEqual(quota.localQuotaForSync(identity).trustedEvidence(for: bucketID)?.observations.map(\.usedPercent),
                           existingLane ? [10, 20] : [20])
            quota.storeReading(snapshot("other@example.com", 30, start.addingTimeInterval(600)),
                               now: start.addingTimeInterval(600))
            await quota.finishPersistence()
            await quota.resolveQuotaSubjectContinuity { _, _ in checks += 1; return true }
            XCTAssertEqual(checks, 1)
            XCTAssertEqual(quota.localQuotaForSync(identity).trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [30])
        }
    }

    func testProviderIDAndMatchingLoginDoNotPersistButDifferingLoginFilters() async throws {
        let home = try makeTemporaryVibeBarHome()
        let vault = QuotaSubjectTestVault()
        let quota = service(home, vault.store())
        let start = Date().addingTimeInterval(-600)
        var login = identity
        login.email = "user@example.com"
        var stable = login
        stable.accountId = "provider-id"
        quota.storeReading(snapshot("other@example.com", 10, start), identity: stable, now: start)
        await quota.finishPersistence()
        quota.storeReading(snapshot(" USER@example.com ", 15, start.addingTimeInterval(300)), identity: login,
                           now: start.addingTimeInterval(300))
        await quota.finishPersistence()
        XCTAssertEqual(vault.writeCount, 0)
        XCTAssertNil(quota.localQuotaForSync(login).trustedIntervals)
        quota.storeReading(snapshot("other@example.com", 20, Date()), identity: login)
        await quota.finishPersistence()
        let differing = quota.localQuotaForSync(login)
        XCTAssertEqual(differing.portableEmail, "other@example.com")
        XCTAssertEqual(differing.trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [20])
    }

    func testMixedDesktopAndCLIAndDifferentCookieSlotsDoNotBind() async throws {
        let now = Date()
        var desktop = snapshot("user@example.com", 20, now)
        desktop.buckets = [.init(id: "gemini_five_hour", title: "Five hours", shortLabel: "5h", usedPercent: 20)]
        let additional = QuotaBucket(id: "gemini_weekly", title: "Weekly", shortLabel: "Week", usedPercent: 55)
        let merged = AntigravityQuotaAdapter.mergingCLI(.init(buckets: [additional], planName: nil, email: nil),
            into: .init(buckets: desktop.buckets, planName: nil, email: desktop.email))
        XCTAssertEqual(merged.email, desktop.email)
        XCTAssertEqual(merged.buckets.count, 2)
        XCTAssertFalse(merged.emailCoversAllBuckets)

        for other in ["other@example.com", nil] as [String?] {
            let combined = MiscQuotaAggregator.aggregate(tool: identity.tool, account: identity, results: [
                .init(slotID: UUID(), sourceLabel: "first", outcome: .success(desktop)),
                .init(slotID: UUID(), sourceLabel: "second", outcome: .success(snapshot(other, 50, now)))
            ], queriedAt: now)
            XCTAssertEqual(combined.email, desktop.email)
            XCTAssertFalse(combined.emailCoversAllBuckets)
            let quota = service(try makeTemporaryVibeBarHome(), QuotaSubjectTestVault().store(),
                                adapter: Adapter(snapshot: combined))
            _ = await quota.refresh(identity)
            await quota.finishPersistence()
            XCTAssertNil(quota.localQuotaForSync(identity).portableEmail)
        }
    }

    func testStartupTimeoutAndClearOrUnboundReadingDoNotRestoreTrust() async throws {
        for mode in ["timeout", "clear", "unbound"] {
            let home = try makeTemporaryVibeBarHome()
            let vault = QuotaSubjectTestVault()
            let first = service(home, vault.store())
            first.storeReading(snapshot("user@example.com", 10, Date()))
            await first.finishPersistence()

            let entered = expectation(description: "Vault read started")
            let unblock = DispatchSemaphore(value: 0)
            let restarted = service(home, vault.store(beforeRead: {
                entered.fulfill()
                _ = unblock.wait(timeout: .now() + 5)
            }), timeout: mode == "timeout" ? 0.05 : 10)
            await fulfillment(of: [entered], timeout: 4)
            if mode == "clear" { restarted.clear(accountId: identity.id) }
            if mode == "unbound" { restarted.storeReading(snapshot(nil, 20, Date())) }
            if mode != "timeout" { unblock.signal() }
            await restarted.finishPersistence()
            XCTAssertTrue(restarted.quotaAccountSubjectsReady)
            XCTAssertNil(restarted.localQuotaForSync(identity).portableEmail)
            if mode == "timeout" { unblock.signal() }
            if mode == "clear" { XCTAssertTrue(vault.namedEntries.isEmpty) }
        }
    }

    func testClearDuringTimedOutFetchStillPreventsASecondFetch() async throws {
        struct BlockingAdapter: QuotaAdapter {
            let tool = ToolType.antigravity
            let entered: XCTestExpectation
            let release: DispatchSemaphore
            func fetch(for account: AccountIdentity) async throws -> AccountQuota {
                entered.fulfill()
                return await withCheckedContinuation { continuation in
                    DispatchQueue.global().async {
                        _ = release.wait(timeout: .now() + 5)
                        continuation.resume(returning: .init(accountId: account.id, tool: tool, buckets: []))
                    }
                }
            }
        }
        let home = try makeTemporaryVibeBarHome()
        let entered = expectation(description: "Adapter starts exactly once")
        entered.assertForOverFulfill = true
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let quota = QuotaService(adapters: [.antigravity: BlockingAdapter(entered: entered, release: release)],
                                 mockProvider: { false }, refreshTimeoutSeconds: 0.1, homeDirectory: home.path)
        let fetch = Task { await quota.refresh(identity) }
        await fulfillment(of: [entered], timeout: 2)
        quota.clear(accountId: identity.id)
        _ = await fetch.value
        let retried = await quota.refresh(identity)
        XCTAssertEqual(retried.error, .network("timeout"))
        XCTAssertNil(quota.localCachedQuota(for: identity.id))
        await quota.finishPersistence()
    }

    func testClaudeSwitchDoesNotCarryResetCreditsOrUnstartedWindow() async throws {
        let claude = AccountIdentity(id: identity.id, tool: .claude, source: .webCookie)
        let old = AccountQuota(accountId: claude.id, tool: .claude, buckets: [
            .init(id: "five_hour", title: "Five hours", shortLabel: "5h", usedPercent: 0, notStarted: true)
        ], email: "old@example.com", resetCredits: .init(availableCount: 2))
        let new = AccountQuota(accountId: claude.id, tool: .claude, buckets: [], email: "new@example.com")
        let quota = service(try makeTemporaryVibeBarHome(), QuotaSubjectTestVault().store(), adapter: Adapter(snapshot: new))
        quota.storeReading(old, identity: claude)
        await quota.finishPersistence()
        let refreshed = await quota.refresh(claude)
        XCTAssertNil(refreshed.resetCredits)
        XCTAssertTrue(refreshed.buckets.isEmpty)
    }

    func testUnavailableVaultKeepsSamplingDeviceLocalAndRetriesAfterBackoff() async throws {
        final class WriteGate: @unchecked Sendable {
            private let lock = NSLock()
            private var available = false
            private var attempts = 0
            var count: Int { lock.withLock { attempts } }
            func recover() { lock.withLock { available = true } }
            func attempt() throws {
                try lock.withLock {
                    attempts += 1
                    if !available { throw CocoaError(.fileWriteNoPermission) }
                }
            }
        }
        let home = try makeTemporaryVibeBarHome()
        let gate = WriteGate()
        let vault = QuotaSubjectTestVault()
        var uptime: TimeInterval = 1_000
        let quota = QuotaService(adapters: [:], mockProvider: { false }, initialAccountIds: [identity.id],
            homeDirectory: home.path, subjectStore: vault.store(beforeWrite: { try gate.attempt() }),
            persistQuotaSubjects: { true }, subjectWriteUptime: { uptime })
        addTeardownBlock { await quota.finishPersistence() }
        var login = identity
        login.email = "login@example.com"
        let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970 / 300) * 300 - 1_500)
        let email = "actual@example.com"
        let reset = start.addingTimeInterval(9_000)
        quota.storeReading(snapshot(email, 70, start, reset: reset), identity: login, now: start)
        await quota.finishPersistence()
        let failed = quota.localQuotaForSync(login)
        XCTAssertNil(SyncQuota.portableAccountFields(failed))
        let paths = VibeBarLocalStore.QuotaPaths(base: VibeBarLocalStore.baseDirectory(homeDirectory: home.path))
        let state = try VibeBarLocalStore.readJSON(QuotaAccountReadingStore.States.self, from: paths.quotaAccountReadingStateURL)
        let unbound = try XCTUnwrap(state[QuotaAccountReadingStore.key(identity.id)])
        XCTAssertEqual(unbound.legacyBoundary, start)
        XCTAssertNil(unbound.boundReadingID)
        XCTAssertEqual(failed.evidence[bucketID]?.observations.map(\.usedPercent), [70])

        gate.recover()
        uptime += 599
        let withinBackoff = start.addingTimeInterval(300)
        quota.storeReading(snapshot(email, 0, withinBackoff, reset: reset.addingTimeInterval(18_000)),
                           identity: login, now: withinBackoff)
        await quota.finishPersistence()
        let confirmation = withinBackoff.addingTimeInterval(300)
        quota.storeReading(snapshot(email, 1, confirmation, reset: reset.addingTimeInterval(18_000)),
                           identity: login, now: confirmation)
        await quota.finishPersistence()
        let fallback = quota.localQuotaForSync(login)
        XCTAssertEqual(gate.count, 1)
        XCTAssertNil(SyncQuota.portableAccountFields(fallback))
        XCTAssertEqual(fallback.evidence[bucketID]?.observations.map(\.usedPercent), [70, 0, 1])
        XCTAssertEqual(fallback.evidence[bucketID]?.cycles.filter(\.isCompleted).count, 1)

        uptime += 1
        let retry = start.addingTimeInterval(900)
        quota.storeReading(snapshot(email, 20, retry, reset: reset.addingTimeInterval(18_000)), identity: login, now: retry)
        await quota.finishPersistence()
        let restored = quota.localQuotaForSync(login)
        XCTAssertEqual(gate.count, 2)
        XCTAssertEqual(vault.writeCount, 1)
        XCTAssertEqual(restored.portableEmail, email)
        XCTAssertEqual(restored.trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [20])
    }

    func testFirstBindingDoesNotInheritSamplesAcrossDisabledSyncAndRestart() async throws {
        let home = try makeTemporaryVibeBarHome()
        let vault = QuotaSubjectTestVault()
        let start = Date().addingTimeInterval(-900)
        let disabled = service(home, vault.store(), enabled: { false })
        disabled.storeReading(snapshot("other@example.com", 42, start), now: start)
        await disabled.finishPersistence()

        let quota = service(home, vault.store())
        let now = start.addingTimeInterval(600)
        quota.storeReading(snapshot("user@example.com", 15, now), now: now)
        await quota.finishPersistence()
        var lookups = 0
        await quota.resolveQuotaSubjectContinuity { _, _ in lookups += 1; return true }
        XCTAssertEqual(lookups, 0)
        XCTAssertEqual(quota.localQuotaForSync(identity).trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [15])

        let restarted = service(home, vault.store())
        await restarted.finishPersistence()
        XCTAssertEqual(restarted.localQuotaForSync(identity).portableEmail, "user@example.com")
        XCTAssertEqual(restarted.localQuotaForSync(identity).trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [15])
    }

    func testUnavailableMigrationLookupStaysPendingAndInheritsOnRetry() async throws {
        let home = try makeTemporaryVibeBarHome()
        let vault = QuotaSubjectTestVault()
        let start = Date().addingTimeInterval(-900)
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        let paths = VibeBarLocalStore.QuotaPaths(base: base)
        // A point from before the upgrade has neither a binding nor an off marker.
        try VibeBarLocalStore.ensureDirectory(base)
        let fill = UsageFillTimelineStore(fileURL: paths.fillTimelineDatabaseURL)
        await fill.observe(snapshot(nil, 10, start), now: start)
        await fill.close()
        let quota = service(home, vault.store())
        let now = start.addingTimeInterval(600)
        quota.storeReading(snapshot("user@example.com", 20, now), now: now)
        await quota.finishPersistence()

        let bytes = try Data(contentsOf: paths.quotaAccountReadingStateURL)
        await quota.resolveQuotaSubjectContinuity { _, _ in nil }
        XCTAssertEqual(try Data(contentsOf: paths.quotaAccountReadingStateURL), bytes)
        XCTAssertEqual(quota.localQuotaForSync(identity).trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [20])
        await quota.resolveQuotaSubjectContinuity { _, _ in true }
        XCTAssertEqual(quota.localQuotaForSync(identity).trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [10, 20])
    }

    func testMixedCursorSlotsSuppressLoginEmailIncludingAfterCacheReload() async throws {
        let home = try makeTemporaryVibeBarHome()
        let vault = QuotaSubjectTestVault()
        let login = AccountIdentity(id: identity.id, tool: .cursor, email: "desktop@example.com", source: .webCookie)
        let now = Date()
        let slots = ["cookie-b@example.com", "cookie-c@example.com"].map { email in
            MiscQuotaAggregator.SlotResult(slotID: UUID(), sourceLabel: "fixture", outcome: .success(
                snapshot(email, 40, now)))
        }
        let reading = MiscQuotaAggregator.aggregate(tool: .cursor, account: login, results: slots, queriedAt: now)
        XCTAssertEqual(reading.email, "cookie-b@example.com")
        let quota = service(home, vault.store(), adapter: Adapter(snapshot: reading))
        await quota.refresh(login)
        await quota.finishPersistence()
        let restarted = service(home, vault.store())
        await restarted.finishPersistence()

        for service in [quota, restarted] {
            let local = service.localQuotaForSync(login)
            XCTAssertNil(SyncQuota.portableAccountFields(local))
            XCTAssertNil(local.trustedEvidence(for: bucketID))
            let seconds = Int64(now.timeIntervalSince1970)
            let entry = SyncQuota.entry(local, scalar: scalar, device: "synthetic-device", now: seconds)
            XCTAssertEqual(entry?.extras.deviceLocal, true)
            var stable = login
            stable.accountId = "provider-id"
            XCTAssertNotNil(SyncQuota.portableAccountFields(service.localQuotaForSync(stable)))
        }
    }

    func testRapidBoundReadingRestoresWithoutFlushingThrottledCache() async throws {
        let home = try makeTemporaryVibeBarHome()
        let vault = QuotaSubjectTestVault()
        let quota = service(home, vault.store())
        let email = "user@example.com"
        let start = Date().addingTimeInterval(-900)
        let first = quota.storeReading(snapshot(email, 10, start), now: start)
        for _ in 0..<200 {
            if quota.localQuotaForSync(identity).portableEmail == email { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(quota.localQuotaForSync(identity).portableEmail, email)
        let next = quota.storeReading(snapshot(email, 20, start.addingTimeInterval(300)),
                                      now: start.addingTimeInterval(300))
        XCTAssertNotEqual(next.readingID, first.readingID)
        for _ in 0..<200 {
            if quota.localQuotaForSync(identity).portableEmail == email { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertEqual(quota.localQuotaForSync(identity).portableEmail, email)
        let restarted = service(home, vault.store())
        await restarted.finishPersistence()
        XCTAssertEqual(restarted.localQuotaForSync(identity).snapshot?.readingID, next.readingID)
        XCTAssertEqual(restarted.localQuotaForSync(identity).portableEmail, email)
    }

    func testTransientVaultReadFailurePreservesSameMailboxIntervals() async throws {
        final class ReadGate: @unchecked Sendable {
            private let lock = NSLock()
            private var failed = false
            func check() throws {
                try lock.withLock {
                    guard failed else {
                        failed = true
                        throw CocoaError(.fileReadNoPermission)
                    }
                }
            }
        }
        let home = try makeTemporaryVibeBarHome()
        let vault = QuotaSubjectTestVault()
        let first = service(home, vault.store())
        let start = Date().addingTimeInterval(-900)
        let email = "user@example.com"
        first.storeReading(snapshot(email, 10, start), now: start)
        await first.finishPersistence()

        let gate = ReadGate()
        let restarted = service(home, vault.store(beforeRead: { try gate.check() }))
        await restarted.finishPersistence()
        XCTAssertNil(restarted.localQuotaForSync(identity).portableEmail)
        let next = start.addingTimeInterval(600)
        restarted.storeReading(snapshot(email, 20, next), now: next)
        await restarted.finishPersistence()
        XCTAssertEqual(vault.writeCount, 1)
        XCTAssertEqual(restarted.localQuotaForSync(identity).trustedEvidence(for: bucketID)?.observations.map(\.usedPercent),
                       [10, 20])
    }

    func testColdClaudeRefreshDoesNotCarryUnverifiedCachedCreditsOrWindows() async throws {
        let home = try makeTemporaryVibeBarHome()
        let account = AccountIdentity(id: identity.id, tool: .claude, source: .webCookie)
        let vault = QuotaSubjectTestVault()
        let first = service(home, vault.store())
        let old = AccountQuota(accountId: account.id, tool: .claude, buckets: [
            .init(id: bucketID, title: "Five hours", shortLabel: "5h", usedPercent: 0, notStarted: true)
        ], email: "old@example.com",
            providerExtras: ProviderExtras(tool: .claude, updatedAt: Date(), subscriptionCredits:
                .claude(prepaid: .available(usd: 12.9), promotions: [])),
            resetCredits: .init(availableCount: 2))
        first.storeReading(old, identity: account)
        await first.finishPersistence()

        let entered = expectation(description: "Waiting for quota subject vault")
        let release = DispatchSemaphore(value: 0)
        let next = AccountQuota(accountId: account.id, tool: .claude, buckets: [], email: "new@example.com",
            providerExtras: ProviderExtras(tool: .claude, updatedAt: Date(), subscriptionCredits:
                .claude(prepaid: .unread(.timedOut), promotions: [])))
        let restarted = service(home, vault.store(beforeRead: {
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
        }), adapter: Adapter(snapshot: next))
        await fulfillment(of: [entered], timeout: 4)
        let fresh = await restarted.refresh(account)
        XCTAssertNil(fresh.resetCredits)
        XCTAssertTrue(fresh.buckets.isEmpty)
        XCTAssertEqual(fresh.providerExtras?.subscriptionCredits, .claude(prepaid: .unread(.timedOut), promotions: []))
        release.signal()
        await restarted.finishPersistence()
    }

    func testReturningToLoginMailboxPublishesOnlyItsNewInterval() async throws {
        let home = try makeTemporaryVibeBarHome()
        let vault = QuotaSubjectTestVault()
        let quota = service(home, vault.store())
        var login = identity
        login.email = "login@example.com"
        let start = Date().addingTimeInterval(-1_200)
        for (index, email) in ["login@example.com", "other@example.com", "login@example.com"].enumerated() {
            let now = start.addingTimeInterval(Double(index * 600))
            quota.storeReading(snapshot(email, Double(index + 1) * 10, now), identity: login, now: now)
            await quota.finishPersistence()
        }
        let local = quota.localQuotaForSync(login)
        let loginTag = SyncQuota.accountHash(.init(identity: login, snapshot: nil), scalar: scalar, device: "synthetic-device")
        XCTAssertEqual(hash(local), loginTag)
        XCTAssertEqual(local.trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [30])
        let restarted = service(home, vault.store())
        await restarted.finishPersistence()
        XCTAssertEqual(hash(restarted.localQuotaForSync(login)), loginTag)
        XCTAssertEqual(restarted.localQuotaForSync(login).trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [30])
    }

    func testClearBeforeMembershipLoadRemovesStoredMailbox() async throws {
        let home = try makeTemporaryVibeBarHome()
        let vault = QuotaSubjectTestVault()
        let first = service(home, vault.store())
        first.storeReading(snapshot("user@example.com", 10, Date()))
        await first.finishPersistence()

        var enabled = false
        let restarted = service(home, vault.store(), enabled: { enabled })
        restarted.clear(accountId: identity.id)
        await restarted.finishPersistence()
        XCTAssertTrue(vault.namedEntries.isEmpty)
        enabled = true
        restarted.quotaSubjectPersistenceChanged(enabled: true, accountIDs: [identity.id])
        await restarted.finishPersistence()
        XCTAssertNil(restarted.localQuotaForSync(identity).portableEmail)
    }

    func testQuotaPublicationReadinessWaitsForMembershipAndVaultLoad() async throws {
        let home = try makeTemporaryVibeBarHome()
        let vault = QuotaSubjectTestVault()
        let first = service(home, vault.store())
        first.storeReading(snapshot("user@example.com", 10, Date()))
        await first.finishPersistence()

        var member = false
        let entered = expectation(description: "Waiting for quota subject vault")
        let release = DispatchSemaphore(value: 0)
        let restarted = service(home, vault.store(beforeRead: {
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
        }), enabled: { member })
        XCTAssertFalse(restarted.quotaAccountSubjectsReady)
        member = true
        restarted.quotaSubjectPersistenceChanged(enabled: true, accountIDs: [identity.id])
        await fulfillment(of: [entered], timeout: 4)
        XCTAssertFalse(restarted.quotaAccountSubjectsReady)
        release.signal()
        await restarted.finishPersistence()
        XCTAssertTrue(restarted.quotaAccountSubjectsReady)
        XCTAssertEqual(restarted.localQuotaForSync(identity).portableEmail, "user@example.com")
    }

    func testUnreadableReadingStateRejectsWritesAndPreservesOriginalBytes() async throws {
        let home = try makeTemporaryVibeBarHome()
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        try VibeBarLocalStore.ensureDirectory(base)
        let paths = VibeBarLocalStore.QuotaPaths(base: base)
        let bytes = Data("{\"existing-subject\":".utf8)
        try bytes.write(to: paths.quotaAccountReadingStateURL)
        let store = QuotaAccountReadingStore(paths: paths, write: {
            try VibeBarLocalStore.writeJSON($0, to: $1, base: $2)
        })
        do {
            try await store.save(.init(migrationDecided: true), for: "synthetic-new-subject")
            XCTFail("An unreadable state file must block updates")
        } catch {
            // The original bytes may still be recoverable outside this store.
        }
        XCTAssertEqual(try Data(contentsOf: paths.quotaAccountReadingStateURL), bytes)
    }

    func testLateBucketPatchCannotRestoreBindingAfterDisablingSync() async throws {
        let home = try makeTemporaryVibeBarHome()
        let vault = QuotaSubjectTestVault()
        var enabled = true
        let running = service(home, vault.store(), enabled: { enabled })
        let reading = running.storeReading(snapshot("user@example.com", 20, Date()))
        await running.finishPersistence()
        XCTAssertEqual(running.localQuotaForSync(identity).portableEmail, "user@example.com")

        enabled = false
        running.quotaSubjectPersistenceChanged(enabled: false, accountIDs: [identity.id])
        var patch = try XCTUnwrap(reading.buckets.first)
        patch.usedPercent = 35
        XCTAssertFalse(running.replaceBucket(patch, for: identity.id, readingID: reading.readingID))
        XCTAssertTrue(running.replaceBucket(patch, for: identity.id, readingID: running.readingID(for: identity.id)))
        await running.finishPersistence()

        let restarted = service(home, vault.store())
        await restarted.finishPersistence()
        let local = restarted.localQuotaForSync(identity)
        XCTAssertEqual(local.snapshot?.buckets.first?.usedPercent, 35)
        XCTAssertNil(local.snapshot?.readingID)
        XCTAssertEqual(local.snapshot?.breaksSubjectContinuity, true)
        XCTAssertNil(local.portableEmail)
    }

    func testVaultFailureBackoffDoesNotSuppressAnotherAccount() async throws {
        let home = try makeTemporaryVibeBarHome()
        let backing = QuotaSubjectTestVault()
        let underlying = backing.store()
        let blockedID = identity.id
        let vault = QuotaAccountSubjectStore(read: underlying.read, write: { id, data in
            if id == blockedID { throw CocoaError(.fileWriteNoPermission) }
            try underlying.write(id, data)
        }, delete: underlying.delete)
        let quota = service(home, vault)
        let now = Date()
        quota.storeReading(snapshot("blocked@example.com", 15, now))
        await quota.finishPersistence()
        XCTAssertNil(quota.localQuotaForSync(identity).portableEmail)

        let other = AccountIdentity(id: "synthetic-second-account", tool: identity.tool, source: .localProbe)
        var reading = snapshot("other@example.com", 25, now)
        reading.accountId = other.id
        quota.storeReading(reading, identity: other)
        await quota.finishPersistence()
        XCTAssertEqual(quota.localQuotaForSync(other).portableEmail, "other@example.com")
        XCTAssertEqual(backing.writeCount, 1)
    }

    func testClearWaitsForDurableDeletionMarkerBeforeTouchingVault() async throws {
        let home = try makeTemporaryVibeBarHome()
        let backing = QuotaSubjectTestVault()
        let underlying = backing.store()
        final class DeleteCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var attempts = 0
            var count: Int { lock.withLock { attempts } }
            func record() { lock.withLock { attempts += 1 } }
        }
        let deleted = DeleteCounter()
        let vault = QuotaAccountSubjectStore(read: underlying.read, write: underlying.write, delete: { _ in
            deleted.record()
            throw CocoaError(.fileWriteNoPermission)
        })
        let quota = service(home, vault)
        quota.storeReading(snapshot("user@example.com", 15, Date()))
        await quota.finishPersistence()
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        let url = VibeBarLocalStore.QuotaPaths(base: base).quotaAccountReadingStateURL
        let original = try Data(contentsOf: url)
        let torn = Data("{".utf8)
        try torn.write(to: url, options: .atomic)

        quota.clear(accountId: identity.id)
        await quota.finishPersistence()
        XCTAssertEqual(deleted.count, 0)
        XCTAssertEqual(try Data(contentsOf: url), torn)
        XCTAssertNil(quota.localCachedQuota(for: identity.id))

        try original.write(to: url, options: .atomic)
        await quota.resolveQuotaSubjectContinuity { _, _ in false }
        XCTAssertEqual(deleted.count, 1)
        let stored = try VibeBarLocalStore.readJSON(QuotaAccountReadingStore.States.self, from: url)
        XCTAssertEqual(stored[QuotaAccountReadingStore.key(identity.id)]?.pendingDeletion, true)
    }

    func testRecoveredStateRestoresStableLoginEvidenceWithoutRestart() async throws {
        let home = try makeTemporaryVibeBarHome()
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        try VibeBarLocalStore.ensureDirectory(base)
        let url = VibeBarLocalStore.QuotaPaths(base: base).quotaAccountReadingStateURL
        try Data("{".utf8).write(to: url)
        let quota = service(home, QuotaSubjectTestVault().store())
        await quota.finishPersistence()
        var login = identity
        login.email = "login@example.com"

        try Data("{}".utf8).write(to: url, options: .atomic)
        let at = Date().addingTimeInterval(-120)
        quota.storeReading(snapshot("login@example.com", 32, at), identity: login, now: at)
        await quota.finishPersistence()
        XCTAssertEqual(quota.localQuotaForSync(login).trustedEvidence(for: bucketID)?.observations.map(\.usedPercent),
                       [32])
    }

    func testFirstReadableSnapshotRestoresSameVaultSubjectAndIntervals() async throws {
        let home = try makeTemporaryVibeBarHome()
        let vault = QuotaSubjectTestVault()
        let first = service(home, vault.store())
        let start = Date().addingTimeInterval(-900)
        let email = "user@example.com"
        first.storeReading(snapshot(email, 10, start), now: start)
        await first.finishPersistence()
        let originalSubject = try XCTUnwrap(vault.namedEntries[identity.id])
        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        let url = VibeBarLocalStore.QuotaPaths(base: base).quotaAccountReadingStateURL
        let originalState = try Data(contentsOf: url)
        try Data("{".utf8).write(to: url, options: .atomic)

        let restarted = service(home, vault.store())
        await restarted.finishPersistence()
        XCTAssertNil(restarted.localQuotaForSync(identity).portableEmail)
        let unavailableAt = start.addingTimeInterval(300)
        restarted.storeReading(snapshot(email, 99, unavailableAt), now: unavailableAt)
        await restarted.finishPersistence()
        try originalState.write(to: url, options: .atomic)
        let at = start.addingTimeInterval(600)
        restarted.storeReading(snapshot(email, 20, at), now: at)
        await restarted.finishPersistence()

        XCTAssertEqual(vault.namedEntries[identity.id], originalSubject)
        XCTAssertEqual(vault.writeCount, 1)
        XCTAssertEqual(restarted.localQuotaForSync(identity).portableEmail, email)
        XCTAssertEqual(restarted.localQuotaForSync(identity).trustedEvidence(for: bucketID)?.observations.map(\.usedPercent),
                       [10, 20])
    }

    func testRoutinePatchPreservesProviderObservationInSameSlot() async throws {
        let home = try makeTemporaryVibeBarHome()
        let quota = service(home, QuotaSubjectTestVault().store())
        let account = AccountIdentity(id: identity.id, tool: .claude, source: .webCookie)
        let now = Date()
        // Keep the fixture away from both edges of a five-minute slot.
        let remainder = now.timeIntervalSince1970.truncatingRemainder(dividingBy: 300)
        if remainder < 1 || remainder > 298 {
            try await Task.sleep(for: .seconds(remainder < 1 ? 1 : 301 - remainder))
        }
        let at = QuotaService.quantizedForecastClock(Date())
        var reading = snapshot("user@example.com", 24, at)
        reading.tool = .claude
        let routine = QuotaBucket(id: "daily_routines", title: "Routines", shortLabel: "Day", usedPercent: 30)
        reading.buckets.append(routine)
        let raw = quota.storeReading(reading, identity: account, now: at)
        await quota.finishPersistence()

        var patch = routine
        patch.usedPercent = 40
        XCTAssertTrue(quota.replaceBucket(patch, for: account.id, readingID: raw.readingID))
        await quota.finishPersistence()
        let updated = quota.localQuotaForSync(account)
        XCTAssertEqual(updated.snapshot?.buckets.first { $0.id == patch.id }?.usedPercent, 40)
        XCTAssertEqual(updated.trustedEvidence(for: bucketID)?.observations.map(\.sampledAt), [at])
    }

    func testRoutinePatchRecordsRealBudgetInTrustedFillHistoryAndForecast() async throws {
        let home = try makeTemporaryVibeBarHome()
        let quota = service(home, QuotaSubjectTestVault().store())
        let account = AccountIdentity(id: identity.id, tool: .claude, source: .webCookie)
        let at = QuotaService.quantizedForecastClock(Date().addingTimeInterval(-600))
        var reading = snapshot("user@example.com", 24, at)
        reading.tool = .claude
        let routine = QuotaBucket(id: "daily_routines", title: "Weekly", shortLabel: "Routine wk",
                                  usedPercent: 80, resetAt: at.addingTimeInterval(4 * 86_400),
                                  rawWindowSeconds: 604_800)
        reading.buckets.append(routine)
        let raw = quota.storeReading(reading, identity: account, now: at)
        await quota.finishPersistence()
        let otherBefore = quota.localQuotaForSync(account).trustedEvidence(for: bucketID)?.observations

        let reset = at.addingTimeInterval(12 * 3_600)
        let patch = QuotaBucket(id: routine.id, title: "Today · 7 / 20", shortLabel: "7/20",
                                usedPercent: 35, resetAt: reset, rawWindowSeconds: 86_400)
        XCTAssertTrue(quota.replaceBucket(patch, for: account.id, readingID: raw.readingID))
        await quota.finishPersistence()

        let local = quota.localQuotaForSync(account)
        XCTAssertEqual(local.trustedEvidence(for: bucketID)?.observations, otherBefore)
        let evidence = try XCTUnwrap(local.trustedEvidence(for: routine.id))
        XCTAssertEqual(evidence.observations.map(\.usedPercent), [35])
        XCTAssertEqual(evidence.observations.map(\.sampledAt), [at])
        let cycle = try XCTUnwrap(evidence.cycles.first)
        XCTAssertEqual(evidence.cycles.count, 1)
        XCTAssertFalse(cycle.isCompleted)
        XCTAssertEqual(cycle.lastUsedPercent, 35)
        XCTAssertEqual(cycle.lastSeenAt, at)
        XCTAssertEqual(cycle.windowEnd, reset)

        let base = VibeBarLocalStore.baseDirectory(homeDirectory: home.path)
        let paths = VibeBarLocalStore.QuotaPaths(base: base)
        let timeline = UsageForecastTimelineStore(fileURL: paths.forecastTimelineDatabaseURL)
        let points = await timeline.points(accountId: account.id, bucketId: routine.id)
        await timeline.close()
        XCTAssertEqual(points.map(\.sampledAt), [at])
        XCTAssertEqual(points.map(\.resetAt), [reset])
        XCTAssertEqual(points.map(\.rawWindowSeconds), [86_400])
    }

    func testLegacyStableIdentityTagsAndReadingEmailPrecedence() {
        let claude = AccountIdentity(id: "claude-web", tool: .claude, email: " USER@example.com ", source: .webCookie)
        let cursor = AccountIdentity(id: "cursor-web", tool: .cursor, email: "cursor@example.com",
                                     accountId: "example-provider-id", source: .webCookie)
        XCTAssertEqual(hash(.init(identity: claude, snapshot: nil)), "ONUtN-YFMxb0u2lDusBcxMcFCDmeYyEgAh-01gjrA6w")
        XCTAssertEqual(hash(.init(identity: cursor, snapshot: nil, portableEmail: "other@example.com")),
                       "35x3b0loHrcB23pgfaXcvIP4cH3cxJxCP3QEPSZI_Uo")
        XCTAssertNotEqual(hash(.init(identity: claude, snapshot: nil, portableEmail: "other@example.com")),
                          hash(.init(identity: claude, snapshot: nil)))
        XCTAssertNil(SyncQuota.portableAccountFields(.init(identity: identity,
            snapshot: snapshot("user@example.com", 20, Date()))))
    }
}
