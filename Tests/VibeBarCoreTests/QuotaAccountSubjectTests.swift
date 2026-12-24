import Foundation
import XCTest
@testable import VibeBarCore

final class QuotaSubjectTestVault: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String: Data] = [:]
    var namedEntries: [String: Data] { lock.withLock { entries } }

    func store(beforeRead: @escaping @Sendable () throws -> Void = {}) -> QuotaAccountSubjectStore {
        .init(read: { [self] in
            let entries = namedEntries
            try beforeRead()
            return entries.map { .init(service: QuotaAccountSubjectStore.service, account: $0.key, data: $0.value) }
        }, write: { [self] id, data in
            lock.withLock { entries[id] = data }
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

    private func service(_ home: URL, _ store: QuotaAccountSubjectStore, adapter: Adapter? = nil) -> QuotaService {
        let service = QuotaService(adapters: adapter.map { [$0.tool: $0] } ?? [:], mockProvider: { false },
                                   initialAccountIds: [identity.id], homeDirectory: home.path, subjectStore: store)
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

    func testRestoresPortableReadingAndClearsVaultWithoutPuttingEmailInCache() async throws {
        let home = try makeTemporaryVibeBarHome()
        let vault = QuotaSubjectTestVault()
        let first = service(home, vault.store(), adapter: Adapter(snapshot: snapshot(" USER@example.com\n", 42, Date())))
        let reading = await first.refresh(identity)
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
        await record(a, 10, slot: 1, resetAt: reset)
        let aHash = hash(quota.localQuotaForSync(identity))
        await record(nil, 40, slot: 2, resetAt: reset)
        XCTAssertNil(SyncQuota.portableAccountFields(quota.localQuotaForSync(identity)))
        XCTAssertNil(quota.localQuotaForSync(identity).trustedEvidence(for: bucketID))

        // A CLI-only cache must restore the closed interval across restart.
        quota = service(home, vault.store())
        await quota.finishPersistence()
        XCTAssertNil(SyncQuota.portableAccountFields(quota.localQuotaForSync(identity)))
        await record(a, 65, slot: 3, resetAt: reset)
        await record(a, 12, slot: 4, resetAt: reset.addingTimeInterval(18_000))
        let afterGap = quota.localQuotaForSync(identity)
        XCTAssertEqual(hash(afterGap), aHash)
        XCTAssertEqual(afterGap.evidence[bucketID]?.cycles.filter(\.isCompleted).count, 2)
        XCTAssertEqual(afterGap.trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [70, 10, 65, 12])
        XCTAssertEqual(afterGap.trustedEvidence(for: bucketID)?.cycles.filter(\.isCompleted).map(\.peakUsedPercent), [70])

        await record(b, 25, slot: 5, resetAt: reset.addingTimeInterval(18_000))
        let switched = quota.localQuotaForSync(identity)
        XCTAssertNotEqual(hash(switched), aHash)
        XCTAssertEqual(switched.trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [25])
        XCTAssertTrue(switched.trustedEvidence(for: bucketID)?.cycles.isEmpty == true)

        await record(a, 26, slot: 6, resetAt: reset.addingTimeInterval(18_000))
        let back = quota.localQuotaForSync(identity)
        XCTAssertEqual(hash(back), aHash)
        XCTAssertEqual(back.trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [26])
        XCTAssertTrue(back.trustedEvidence(for: bucketID)?.cycles.isEmpty == true)

        var replacement = try XCTUnwrap(back.snapshot?.buckets.first)
        replacement.usedPercent = 27
        quota.replaceBucket(replacement, for: identity.id)
        await quota.finishPersistence()
        let derived = quota.localQuotaForSync(identity)
        XCTAssertEqual(derived.snapshot?.readingID, back.snapshot?.readingID)
        XCTAssertEqual(hash(derived), aHash)
        XCTAssertEqual(derived.trustedIntervals, back.trustedIntervals)
        XCTAssertEqual(derived.trustedEvidence(for: bucketID)?.observations.map(\.usedPercent), [26])
    }

    func testRefillObservedInAnUntrustedReadingCannotCloseATrustedCycle() async throws {
        let quota = service(try makeTemporaryVibeBarHome(), QuotaSubjectTestVault().store())
        await quota.finishPersistence()
        let start = Date().addingTimeInterval(-900)
        let refill = start.addingTimeInterval(300)
        let returnToDesktop = start.addingTimeInterval(600)
        let reset = start.addingTimeInterval(18_000)
        let nextReset = reset.addingTimeInterval(18_000)
        let email = "user@example.com"
        quota.storeReading(snapshot(email, 70, start, reset: reset), now: start)
        await quota.finishPersistence()
        quota.storeReading(snapshot(nil, 10, refill, reset: nextReset), now: refill)
        await quota.finishPersistence()
        quota.storeReading(snapshot(email, 20, returnToDesktop, reset: nextReset), now: returnToDesktop)
        await quota.finishPersistence()

        let local = quota.localQuotaForSync(identity)
        XCTAssertEqual(local.evidence[bucketID]?.cycles.filter(\.isCompleted).count, 1)
        XCTAssertEqual(local.trustedEvidence(for: bucketID)?.cycles.filter(\.isCompleted).count, 0)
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
            XCTAssertEqual(restarted.localQuotaForSync(identity).portableEmail, email)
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
