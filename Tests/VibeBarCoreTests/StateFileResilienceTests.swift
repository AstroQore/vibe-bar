import XCTest
@testable import VibeBarCore

/// A state file that is there but cannot be read is *unknown*, never empty.
/// Every test here builds a damaged file in a temporary directory and checks
/// the one thing that matters: nothing the user had is written over.
final class StateFileResilienceTests: XCTestCase {
    private var directory: URL!
    private let garbage = Data("{\"entries\": [ truncated".utf8)

    override func setUpWithError() throws {
        try super.setUpWithError()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarStateFileTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
        try super.tearDownWithError()
    }

    private struct Payload: Codable, Equatable { var values: [Int] }

    private func decodePayload(_ data: Data) throws -> Payload {
        try JSONDecoder().decode(Payload.self, from: data)
    }

    private func isPayload(_ data: Data) -> Bool { (try? decodePayload(data)) != nil }

    private func encode(_ payload: Payload) throws -> Data { try JSONEncoder().encode(payload) }

    private func names() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }

    private func quarantined(_ file: String) throws -> [String] {
        try names().filter { $0.hasPrefix(file + ".bad-") }
    }

    // MARK: - LastGoodStateFile

    func testMissingFileReadsAsMissingEvenWithABackup() throws {
        let url = directory.appendingPathComponent("state.json")
        try encode(Payload(values: [1])).write(to: directory.appendingPathComponent("state.json.bak"))
        var file = LastGoodStateFile(url: url, maxBytes: 1024)
        guard case .missing = file.read(decodePayload) else { return XCTFail("expected .missing") }
    }

    func testWriteKeepsThePreviousValidGenerationAsBackup() throws {
        let url = directory.appendingPathComponent("state.json")
        var file = LastGoodStateFile(url: url, maxBytes: 1024)
        try file.write(encode(Payload(values: [1])), isValid: isPayload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.backupURL.path), "nothing to back up yet")

        try file.write(encode(Payload(values: [1, 2])), isValid: isPayload)
        XCTAssertEqual(try decodePayload(Data(contentsOf: file.backupURL)), Payload(values: [1]))
        XCTAssertEqual(try decodePayload(Data(contentsOf: url)), Payload(values: [1, 2]))

        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
        let backupMode = try FileManager.default.attributesOfItem(atPath: file.backupURL.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(backupMode?.intValue, 0o600)
    }

    func testAFreshValueValidatesAFileItDidNotWrite() throws {
        let url = directory.appendingPathComponent("state.json")
        try encode(Payload(values: [7])).write(to: url)
        var file = LastGoodStateFile(url: url, maxBytes: 1024)
        try file.write(encode(Payload(values: [8])), isValid: isPayload)
        XCTAssertEqual(try decodePayload(Data(contentsOf: file.backupURL)), Payload(values: [7]))
    }

    func testCorruptFileFallsBackToBackupAndIsCopiedAside() throws {
        let url = directory.appendingPathComponent("state.json")
        var file = LastGoodStateFile(url: url, maxBytes: 1024)
        try file.write(encode(Payload(values: [1])), isValid: isPayload)
        try file.write(encode(Payload(values: [1, 2])), isValid: isPayload)
        try garbage.write(to: url)

        var reader = LastGoodStateFile(url: url, maxBytes: 1024)
        guard case .recovered(let value) = reader.read(decodePayload) else { return XCTFail("expected .recovered") }
        XCTAssertEqual(value, Payload(values: [1]))
        let bad = try quarantined("state.json")
        XCTAssertEqual(bad.count, 1)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(bad[0])), garbage)
        XCTAssertEqual(try Data(contentsOf: url), garbage, "a read never rewrites the file")

        // The next write keeps the backup (the bad file is not a generation
        // worth keeping) and does not quarantine the same bytes twice.
        try reader.write(encode(Payload(values: [1, 3])), isValid: isPayload)
        XCTAssertEqual(try decodePayload(Data(contentsOf: reader.backupURL)), Payload(values: [1]))
        XCTAssertEqual(try quarantined("state.json").count, 1)
    }

    func testUnreadableWithoutUsableBackupIsUnknownAndUntouched() throws {
        let url = directory.appendingPathComponent("state.json")
        try garbage.write(to: url)
        try Data("also not json".utf8).write(to: directory.appendingPathComponent("state.json.bak"))
        var file = LastGoodStateFile(url: url, maxBytes: 1024)
        XCTAssertTrue(file.read(decodePayload).isUnreadable)
        XCTAssertTrue(file.read(decodePayload).isUnreadable)
        XCTAssertEqual(try Data(contentsOf: url), garbage)
        XCTAssertEqual(try quarantined("state.json").count, 1, "repeat reads of one damage keep one copy")
    }

    func testOversizedFileCountsAsCorrupt() throws {
        let url = directory.appendingPathComponent("state.json")
        try Data(repeating: 0x20, count: 64).write(to: url)
        var file = LastGoodStateFile(url: url, maxBytes: 16)
        XCTAssertTrue(file.read(decodePayload).isUnreadable)
    }

    func testQuarantineKeepsOnlyTheNewestThree() throws {
        let url = directory.appendingPathComponent("state.json")
        var file = LastGoodStateFile(url: url, maxBytes: 1024)
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        for index in 0..<5 {
            try Data("broken \(index)".utf8).write(to: url)
            _ = file.read(now: base.addingTimeInterval(Double(index) * 60), decodePayload)
        }
        let bad = try quarantined("state.json")
        XCTAssertEqual(bad.count, LastGoodStateFile.retainedQuarantineCount)
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent(bad.last!), encoding: .utf8), "broken 4")
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent(bad.first!), encoding: .utf8), "broken 2")
        XCTAssertTrue(bad.allSatisfy { $0.range(of: #"^state\.json\.bad-\d{8}T\d{6}Z(-\d+)?$"#, options: .regularExpression) != nil })
    }

    func testRemoveAllClearsBackupAndQuarantine() throws {
        let url = directory.appendingPathComponent("state.json")
        var file = LastGoodStateFile(url: url, maxBytes: 1024)
        try file.write(encode(Payload(values: [1])), isValid: isPayload)
        try file.write(encode(Payload(values: [2])), isValid: isPayload)
        try garbage.write(to: url)
        _ = file.read(decodePayload)
        try Data("unrelated".utf8).write(to: directory.appendingPathComponent("other.json"))

        file.removeAll()
        XCTAssertEqual(try names(), ["other.json"])
    }

    // MARK: - Atomic-write leftovers

    func testQuotaLeftoverSweepRemovesOnlyOldExactMatches() throws {
        let hash = String(repeating: "ab", count: 32)
        let old = Date(timeIntervalSince1970: 1_800_000_000)
        let now = old.addingTimeInterval(AtomicWriteLeftovers.minimumAge + 60)
        let keep = [
            "quota-v1-\(hash).json",                       // the cache itself
            "quota-v1-\(hash).json.sb-1a2b3c4d-Ab12Cd.tmp",  // trailing text
            "quota-v1-\(hash.prefix(10)).json.sb-1a2b3c4d-Ab12Cd", // not a cache name
            "settings.json.sb-1a2b3c4d-Ab12Cd",            // another file's temporary
            "quota-v1-\(hash).json.sb-1a2b3c4-Ab12Cd",     // short first group
            "notes.txt"
        ]
        let remove = "quota-v1-\(hash).json.sb-1a2b3c4d-Ab12Cd"
        let young = "quota-v1-\(String(repeating: "cd", count: 32)).json.sb-9f8e7d6c-Zz99Yy"
        for name in keep + [remove, young] {
            let url = directory.appendingPathComponent(name)
            try Data("x".utf8).write(to: url)
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
        }
        try FileManager.default.setAttributes(
            [.modificationDate: now.addingTimeInterval(-30)],
            ofItemAtPath: directory.appendingPathComponent(young).path
        )

        let removed = QuotaCacheStore.sweepAtomicWriteLeftovers(in: directory, now: now)
        XCTAssertEqual(removed, 1)
        XCTAssertEqual(try names(), (keep + [young]).sorted())
    }

    func testQuotaRefreshKeepsUnreadableBytesInBoundedCopies() throws {
        let quota = AccountQuota(accountId: "acct", tool: .claude, buckets: [], queriedAt: Date())
        let paths = VibeBarLocalStore.QuotaPaths(base: directory)
        let cacheDirectory = paths.quotaDirectory
        let cacheURL = cacheDirectory
            .appendingPathComponent(QuotaCacheStore.cacheFileComponent(for: quota.accountId))
            .appendingPathExtension("json")
        try QuotaCacheStore.save(quota, base: directory)
        var recentDamage: [Data] = []
        for index in 0..<12 {
            let damaged = Data("{\"tool\":\"future-\(index)\"}".utf8)
            try damaged.write(to: cacheURL, options: .atomic)
            XCTAssertNil(QuotaCacheStore.load(accountId: quota.accountId, base: directory))

            try QuotaCacheStore.save(quota, base: directory)

            let copies = try FileManager.default.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil)
                .filter { $0.lastPathComponent.hasPrefix(cacheURL.lastPathComponent + ".bad-") }
            XCTAssertEqual(copies.count, min(index + 1, LastGoodStateFile.retainedQuarantineCount))
            recentDamage.append(damaged)
            let retainedBytes = try copies.map { try Data(contentsOf: $0) }
            XCTAssertEqual(Set(retainedBytes), Set(recentDamage.suffix(LastGoodStateFile.retainedQuarantineCount)))
            XCTAssertEqual(QuotaCacheStore.load(accountId: quota.accountId, base: directory)?.tool, .claude)
        }

        try QuotaCacheStore.delete(accountId: quota.accountId, base: directory)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cacheDirectory.path), [])
    }

    func testQuotaRefreshKeepsUnreadableLegacyBytesUnderHashedLimit() throws {
        let quota = AccountQuota(accountId: "legacy-acct", tool: .claude, buckets: [], queriedAt: Date())
        let cacheDirectory = VibeBarLocalStore.QuotaPaths(base: directory).quotaDirectory
        let legacyURL = cacheDirectory.appendingPathComponent("legacy-acct.json")
        let cacheURL = cacheDirectory
            .appendingPathComponent(QuotaCacheStore.cacheFileComponent(for: quota.accountId))
            .appendingPathExtension("json")
        let quarantine = LastGoodStateFile(url: cacheURL, maxBytes: .max)
        try QuotaCacheStore.save(quota, base: directory)
        for index in 0..<3 {
            try Data("broken current \(index)".utf8).write(to: cacheURL)
            try QuotaCacheStore.save(quota, base: directory)
        }

        try garbage.write(to: legacyURL)
        try QuotaCacheStore.save(quota, base: directory)

        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyURL.path))
        let names = quarantine.quarantinedNames()
        XCTAssertEqual(names.count, LastGoodStateFile.retainedQuarantineCount)
        let latest = try XCTUnwrap(names.last)
        XCTAssertEqual(try Data(contentsOf: cacheDirectory.appendingPathComponent(latest)), garbage)
        XCTAssertFalse(names.contains { $0.contains("legacy-acct") })
        XCTAssertEqual(QuotaCacheStore.load(accountId: quota.accountId, base: directory)?.tool, .claude)
    }

    func testQuotaRefreshDoesNotReplaceFileWhenQuarantineCopyFails() throws {
        let quota = AccountQuota(accountId: "acct", tool: .claude, buckets: [], queriedAt: Date())
        let cacheDirectory = VibeBarLocalStore.QuotaPaths(base: directory).quotaDirectory
        let cacheURL = cacheDirectory
            .appendingPathComponent(QuotaCacheStore.cacheFileComponent(for: quota.accountId))
            .appendingPathExtension("json")
        let fm = FileManager.default
        try QuotaCacheStore.save(quota, base: directory)
        try garbage.write(to: cacheURL)
        // The cache can be atomically replaced through its writable directory,
        // but the original bytes cannot be read for quarantine.
        try fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: cacheURL.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cacheURL.path) }
        XCTAssertThrowsError(try QuotaCacheStore.save(quota, base: directory))
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cacheURL.path)
        XCTAssertEqual(try Data(contentsOf: cacheURL), garbage)
        XCTAssertTrue(LastGoodStateFile(url: cacheURL, maxBytes: .max).quarantinedNames().isEmpty)
    }

    func testQuarantineCopySkipsOnlyIdenticalBytes() throws {
        let url = directory.appendingPathComponent("state.json")
        let file = LastGoodStateFile(url: url, maxBytes: 2)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        try Data("first".utf8).write(to: url)
        try file.copyToQuarantine(now: now)
        try file.copyToQuarantine(now: now)
        XCTAssertEqual(try quarantined(url.lastPathComponent).count, 1)
        try Data("other".utf8).write(to: url)
        try file.copyToQuarantine(now: now)
        XCTAssertEqual(try quarantined(url.lastPathComponent).count, 2)
    }

    func testLeftoverTargetParsing() {
        XCTAssertEqual(AtomicWriteLeftovers.leftoverTarget(of: "a.json.sb-12345678-abcdef"), "a.json")
        XCTAssertNil(AtomicWriteLeftovers.leftoverTarget(of: ".sb-12345678-abcdef"))
        XCTAssertNil(AtomicWriteLeftovers.leftoverTarget(of: "a.json.sb-1234567-abcdef"))
        XCTAssertNil(AtomicWriteLeftovers.leftoverTarget(of: "a.json"))
    }

    // MARK: - Stores

    func testCostHistoryNeverSavesOverAnUnreadableFile() async throws {
        let url = directory.appendingPathComponent("cost_history.json")
        try garbage.write(to: url)
        let store = CostHistoryStore(fileURL: url, timeZone: TimeZone(secondsFromGMT: 0)!)
        await store.mergeSeries(
            [DailyCostPoint(date: Date(timeIntervalSince1970: 1_800_000_000), costUSD: 1, totalTokens: 10)],
            tool: .codex,
            retentionDays: CostDataSettings.unlimitedRetentionDays
        )
        await store.flushPendingWrites()
        XCTAssertEqual(try Data(contentsOf: url), garbage)
    }

    func testCostHistoryRecoversFromItsBackup() async throws {
        let url = directory.appendingPathComponent("cost_history.json")
        let utc = TimeZone(secondsFromGMT: 0)!
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        let writer = CostHistoryStore(fileURL: url, timeZone: utc)
        await writer.mergeSeries([DailyCostPoint(date: day, costUSD: 5, totalTokens: 50)],
                                 tool: .codex, retentionDays: CostDataSettings.unlimitedRetentionDays)
        await writer.flushPendingWrites()
        // A second store writes once more, so the first generation becomes `.bak`.
        let second = CostHistoryStore(fileURL: url, timeZone: utc)
        await second.mergeSeries([DailyCostPoint(date: day, costUSD: 6, totalTokens: 60)],
                                 tool: .codex, retentionDays: CostDataSettings.unlimitedRetentionDays)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path + ".bak"))
        try garbage.write(to: url)

        let reader = CostHistoryStore(fileURL: url, timeZone: utc)
        let history = await reader.history(for: .codex, now: day,
                                           retentionDays: CostDataSettings.unlimitedRetentionDays)
        XCTAssertEqual(history.days.map(\.costUSD).max(), 5)
    }

    func testSubscriptionHistoryNeverSavesOverAnUnreadableFile() async throws {
        let url = directory.appendingPathComponent("subscription_history.json")
        try garbage.write(to: url)
        let store = SubscriptionHistoryStore(fileURL: url)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let bucket = QuotaBucket(id: "five_hour", title: "5h", shortLabel: "5h", usedPercent: 40,
                                 resetAt: start.addingTimeInterval(18_000), rawWindowSeconds: 18_000)
        await store.observe(AccountQuota(accountId: "acct", tool: .claude, buckets: [bucket], queriedAt: start), now: start)
        await store.flushPendingWrites()
        XCTAssertEqual(try Data(contentsOf: url), garbage)
    }

    func testSubscriptionHistoryOtherSchemaVersionStillStartsFresh() async throws {
        let url = directory.appendingPathComponent("subscription_history.json")
        try Data(#"{"schemaVersion": 1, "samples": "old shape"}"#.utf8).write(to: url)
        let store = SubscriptionHistoryStore(fileURL: url)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let bucket = QuotaBucket(id: "five_hour", title: "5h", shortLabel: "5h", usedPercent: 40,
                                 resetAt: start.addingTimeInterval(18_000), rawWindowSeconds: 18_000)
        await store.observe(AccountQuota(accountId: "acct", tool: .claude, buckets: [bucket], queriedAt: start), now: start)
        await store.flushPendingWrites()
        let header = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        XCTAssertEqual(header?["schemaVersion"] as? Int, 2, "a known older schema is a deliberate discard, as before")
    }

    func testSubscriptionHistoryPreservesNewerSchemaWithOrWithoutBackup() async throws {
        let future = Data(#"{"schemaVersion":99,"futureCycles":[123]}"#.utf8)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let bucket = QuotaBucket(id: "five_hour", title: "5h", shortLabel: "5h", usedPercent: 40,
                                 resetAt: start.addingTimeInterval(18_000), rawWindowSeconds: 18_000)
        let quota = AccountQuota(accountId: "acct", tool: .claude, buckets: [bucket], queriedAt: start)

        for withBackup in [false, true] {
            let url = directory.appendingPathComponent("subscription_history-\(withBackup).json")
            let backupURL = url.appendingPathExtension("bak")
            if withBackup {
                let seed = SubscriptionHistoryStore(fileURL: url)
                await seed.observe(quota, now: start)
                await seed.flushPendingWrites()
                try FileManager.default.copyItem(at: url, to: backupURL)
            }
            try future.write(to: url, options: .atomic)

            let store = SubscriptionHistoryStore(fileURL: url)
            let recovered = await store.samples(accountId: quota.accountId, bucketId: bucket.id)
            XCTAssertEqual(recovered.count, withBackup ? 1 : 0)
            await store.observe(quota, now: start.addingTimeInterval(60))
            await store.flushPendingWrites()

            XCTAssertEqual(try Data(contentsOf: url), future)
            let copyName = try XCTUnwrap(quarantined(url.lastPathComponent).first)
            XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(copyName)), future)
        }
    }

    func testSubscriptionHistoryPreservesOversizedNewerPrimaryWithReadableBackup() async throws {
        let url = directory.appendingPathComponent("subscription_history.json")
        let backupURL = url.appendingPathExtension("bak")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let bucket = QuotaBucket(id: "five_hour", title: "5h", shortLabel: "5h", usedPercent: 40,
                                 resetAt: start.addingTimeInterval(18_000), rawWindowSeconds: 18_000)
        let quota = AccountQuota(accountId: "acct", tool: .claude, buckets: [bucket], queriedAt: start)
        let seed = SubscriptionHistoryStore(fileURL: url)
        await seed.observe(quota, now: start)
        await seed.flushPendingWrites()
        let backup = try Data(contentsOf: url)
        try backup.write(to: backupURL)

        var future = Data(#"{"schemaVersion":99,"padding":""#.utf8)
        future.append(Data(repeating: 0x61, count: 16 * 1024 * 1024))
        future.append(Data(#""}"#.utf8))
        try future.write(to: url, options: .atomic)

        let store = SubscriptionHistoryStore(fileURL: url)
        let recovered = await store.samples(accountId: quota.accountId, bucketId: bucket.id)
        XCTAssertEqual(recovered.count, 1)
        await store.importLegacyTimeline([])
        await store.observe(quota, now: start.addingTimeInterval(60))
        await store.flushPendingWrites()
        XCTAssertEqual(try Data(contentsOf: url), future)
        XCTAssertEqual(try Data(contentsOf: backupURL), backup)

        // An already-loaded store must also recheck a replaced primary at write time.
        await seed.observe(quota, now: start.addingTimeInterval(120))
        await seed.flushPendingWrites()
        XCTAssertEqual(try Data(contentsOf: url), future)
        XCTAssertEqual(try Data(contentsOf: backupURL), backup)
    }

    func testChatGPTChatLearningNeverSavesOverAnUnreadableFile() async throws {
        let url = directory.appendingPathComponent("learning.json")
        try garbage.write(to: url)
        let store = ChatGPTChatAllowanceStore(url: url)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let result = try await store.observe(
            localAccount: "local", identity: ChatGPTChatParser.identity("synthetic-user"), plan: "pro",
            samples: [ChatGPTChatAllowanceSample(id: "deep_research", remaining: 10,
                                                 resetAt: now.addingTimeInterval(86_400), observedAt: now)]
        )
        XCTAssertNotNil(result["deep_research"], "the observation is still answered")
        XCTAssertEqual(try Data(contentsOf: url), garbage)
    }

    func testAntigravityLabelsNeverSaveOverAnUnreadableFile() throws {
        let url = AntigravityModelLabelStore.fileURL(homeDirectory: directory.path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try garbage.write(to: url)

        let merged = AntigravityModelLabelStore.merge(["MODEL_PLACEHOLDER_M1": "Model One"], homeDirectory: directory.path)
        XCTAssertEqual(merged.resolve("MODEL_PLACEHOLDER_M1"), "Model One")
        XCTAssertEqual(try Data(contentsOf: url), garbage)
    }

    func testAntigravityLabelsRecoverFromBackup() throws {
        AntigravityModelLabelStore.merge(["MODEL_PLACEHOLDER_M1": "Model One"], homeDirectory: directory.path)
        AntigravityModelLabelStore.merge(["MODEL_PLACEHOLDER_M2": "Model Two"], homeDirectory: directory.path)
        let url = AntigravityModelLabelStore.fileURL(homeDirectory: directory.path)
        try garbage.write(to: url)

        let merged = AntigravityModelLabelStore.merge(["MODEL_PLACEHOLDER_M3": "Model Three"], homeDirectory: directory.path)
        XCTAssertEqual(merged.resolve("MODEL_PLACEHOLDER_M1"), "Model One", "the backup's labels survive")
        let reloaded = AntigravityModelLabelStore.load(homeDirectory: directory.path)
        XCTAssertEqual(reloaded.resolve("MODEL_PLACEHOLDER_M1"), "Model One")
        XCTAssertEqual(reloaded.resolve("MODEL_PLACEHOLDER_M3"), "Model Three")
    }

    @MainActor
    func testUnparsableSettingsFileIsCopiedAsideBeforeDefaultsAreWritten() throws {
        let url = directory.appendingPathComponent("settings.json")
        let damaged = Data("{\"refreshIntervalSeconds\": 300, ".utf8)
        try damaged.write(to: url)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "StateFileResilienceTests.\(UUID().uuidString)"))
        _ = SettingsStore(userDefaults: defaults, settingsURL: url)

        let bad = try quarantined("settings.json")
        XCTAssertEqual(bad.count, 1)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent(bad[0])), damaged)
        XCTAssertNotNil(SettingsDocument.read(from: url), "the app still gets a working settings file")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + ".bak"), "settings.json gets no .bak")
    }

    // MARK: - Freshness

    func testAccountClassFailureMarksTheFreshnessLineAsRequiringAction() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let credential = QuotaFreshnessLabel.describe(
            lastSuccessAt: now.addingTimeInterval(-7_200), lastAttemptAt: now.addingTimeInterval(-60),
            errorMessage: QuotaError.needsLogin.userFacingMessage, staleAfter: 600,
            errorRequiresAction: QuotaError.needsLogin.isCredentialState, now: now
        )
        XCTAssertEqual(credential?.requiresAction, true)

        let transient = QuotaFreshnessLabel.describe(
            lastSuccessAt: now.addingTimeInterval(-7_200), lastAttemptAt: now.addingTimeInterval(-60),
            errorMessage: QuotaError.rateLimited.userFacingMessage, staleAfter: 600,
            errorRequiresAction: QuotaError.rateLimited.isCredentialState, now: now
        )
        XCTAssertEqual(transient?.requiresAction, false)

        // Stale without a current failure is not an account problem.
        let stale = QuotaFreshnessLabel.describe(
            lastSuccessAt: now.addingTimeInterval(-7_200), lastAttemptAt: nil,
            errorMessage: nil, staleAfter: 600, errorRequiresAction: true, now: now
        )
        XCTAssertEqual(stale?.requiresAction, false)
    }
}
