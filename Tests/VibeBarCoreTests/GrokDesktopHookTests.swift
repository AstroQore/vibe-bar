import XCTest
@testable import VibeBarCore

final class GrokDesktopHookTests: XCTestCase {
    private let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var base: URL { VibeBarLocalStore.baseDirectory(homeDirectory: home.path) }

    override func setUpWithError() throws {
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: home)
    }

    private func payload(_ id: String = "turn", event: String = "stop") -> Data {
        Data(#"""
        {"cursor_version":"headless","input_tokens":99898,"output_tokens":839,"cache_read_tokens":70272,"cache_write_tokens":10,
         "model_id":"unknown-test","conversation_id":"desktop","generation_id":"\#(id)",
         "hook_event_name":"\#(event)","status":"completed","loop_count":1,
         "text":"private","transcript_path":"private","user_email":"private",
         "workspace_roots":["private"],"model_params":{"a":"private"}}
        """#.utf8)
    }

    private func turn(_ id: String = "turn") throws -> GrokDesktopTurn {
        try JSONDecoder().decode(GrokDesktopTurn.self, from: payload(id))
    }

    @discardableResult
    private func invoke(_ data: Data) throws -> TimeInterval {
        let url = home.appendingPathComponent("stdin")
        try data.write(to: url)
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let out = Pipe()
        let start = ProcessInfo.processInfo.systemUptime
        let code = GrokDesktopHook.run(home: home.path, input: input.fileDescriptor,
                                       output: out.fileHandleForWriting.fileDescriptor)
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        try out.fileHandleForWriting.close()
        XCTAssertEqual(code, 0)
        XCTAssertEqual(out.fileHandleForReading.readDataToEndOfFile(), Data("{}\n".utf8))
        return elapsed
    }

    func testReceiverConsentBoundsPrivacyAndDuplicates() throws {
        XCTAssertFalse(AppSettings.default.grokDesktopHookEnabled)
        var settings = AppSettings.default
        settings.grokDesktopHookEnabled = true
        let encoded = try JSONEncoder().encode(settings)
        XCTAssertTrue(try JSONDecoder().decode(AppSettings.self, from: encoded).grokDesktopHookEnabled)
        try invoke(payload())
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: base.path).isEmpty)
        try encoded.write(to: base.appendingPathComponent("settings.json"))
        let malformed = try invoke(Data("[".utf8))
        try invoke(Data("{}".utf8))
        let oversized = try invoke(Data(repeating: 32, count: GrokDesktopHook.limit + 1))
        XCTAssertTrue(GrokDesktopHook.pending(home: home.path).records.isEmpty)
        try enable()
        let valid = try invoke(payload())
        try invoke(payload(event: "afterAgentResponse"))
        XCTAssertLessThan(max(malformed, oversized), 0.1 + 20 * valid)
        XCTAssertEqual(GrokDesktopHook.pending(home: home.path).records.count, 1)
        let log = base.appendingPathComponent(GrokDesktopHook.file)
        XCTAssertFalse(String(decoding: try Data(contentsOf: log), as: UTF8.self).contains("private"))
        let attrs = try FileManager.default.attributesOfItem(atPath: log.path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)
    }

    func testIncompletePipeHasDeadline() throws {
        let input = Pipe()
        let output = Pipe()
        let start = ProcessInfo.processInfo.systemUptime
        let code = GrokDesktopHook.run(home: home.path, input: input.fileHandleForReading.fileDescriptor,
                                       output: output.fileHandleForWriting.fileDescriptor)
        XCTAssertEqual(code, 0)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1)
        try output.fileHandleForWriting.close()
        XCTAssertEqual(output.fileHandleForReading.readDataToEndOfFile(), Data("{}\n".utf8))
        try input.fileHandleForWriting.close()
    }

    private func enable(_ sessions: [String] = ["desktop"], privacy: Bool = false) throws {
        var settings = AppSettings.default
        settings.grokDesktopHookEnabled = true
        settings.costData.privacyModeEnabled = privacy
        try JSONEncoder().encode(settings).write(to: base.appendingPathComponent("settings.json"))
        for id in sessions {
            try FileManager.default.createDirectory(
                at: home.appendingPathComponent(".grok/agent-host-daemon/sessions/" + id),
                withIntermediateDirectories: true)
        }
    }

    func testCursorAppAndAgentAndUnverifiedHeadless() async throws {
        try enable([])
        for version in ["2.3.1", "2026.12.01", "1.0.0"] {
            try invoke(Data(String(decoding: payload(), as: UTF8.self)
                .replacingOccurrences(of: "headless", with: version).utf8))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: base.appendingPathComponent(GrokDesktopHook.file).path))
        try invoke(payload())
        let ledger = try UsageEventLedger(url: base.appendingPathComponent("ledger.sqlite3"))
        let result = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        XCTAssertEqual(result?.allTimeTokens, 0)
    }

    func testPrivacyAndModelAllowlist() throws {
        try enable()
        for model in ["/private/foo", "user@example.org", "a\\\\b", String(repeating: "a", count: 97)] {
            try invoke(Data(String(decoding: payload(), as: UTF8.self)
                .replacingOccurrences(of: "unknown-test", with: model).utf8))
        }
        let row = try XCTUnwrap(GrokDesktopHook.pending(home: home.path).records.first)
        XCTAssertNil(row.turn.model_id)
        XCTAssertNil(row.turn.event(at: Date()).nativeIdentity)
        XCTAssertEqual(row.turn.event(at: Date()).model, "unknown")
        try enable(privacy: true)
        GrokDesktopHook.erase(home: home.path)
        try invoke(payload())
        XCTAssertTrue(GrokDesktopHook.pending(home: home.path).records.isEmpty)
    }

    func testFullOutputPipeAndDelayedLock() throws {
        let pipe = Pipe()
        let fd = pipe.fileHandleForWriting.fileDescriptor
        let flags = fcntl(fd, F_GETFL)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        var buffer = [UInt8](repeating: 0, count: 4096)
        while Darwin.write(fd, &buffer, 4096) > 0 {}
        _ = fcntl(fd, F_SETFL, flags)
        let start = ProcessInfo.processInfo.systemUptime
        XCTAssertEqual(GrokDesktopHook.run(home: home.path, input: FileHandle.nullDevice.fileDescriptor, output: fd), 0)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1)
        try enable()
        try invoke(payload())
        let db = try XCTUnwrap(TimelineSQLite(url: base.appendingPathComponent(GrokDesktopHook.file)))
        defer { db.close() }
        XCTAssertTrue(db.exec("BEGIN EXCLUSIVE"))
        let elapsed = try invoke(payload("blocked"))
        XCTAssertLessThan(elapsed, 0.5)
        XCTAssertTrue(db.exec("ROLLBACK"))
        XCTAssertEqual(GrokDesktopHook.pending(home: home.path).records.count, 2)
        print("Synthetic busy SQLite receiver (s)", elapsed)
    }

    func testLateDirectoryAndUnverifiedExpiry() async throws {
        try enable([])
        try invoke(payload("opaque-generation"))
        let db = base.appendingPathComponent(GrokDesktopHook.file)
        let contents = String(decoding: try Data(contentsOf: db), as: UTF8.self)
        XCTAssertFalse(contents.contains("opaque-generation"))
        XCTAssertFalse(contents.contains("desktop\""))
        let ledger = try UsageEventLedger(url: base.appendingPathComponent("ledger.sqlite3"))
        _ = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        try enable()
        let accepted = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        XCTAssertEqual(accepted?.allTimeTokens, 100737)
        try invoke(payload("moved"))
        try FileManager.default.moveItem(at: home.appendingPathComponent(".grok/agent-host-daemon/sessions/desktop"),
                                         to: home.appendingPathComponent("moved"))
        let moved = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        XCTAssertEqual(moved?.allTimeTokens, 201474)
        try invoke(payload("unverified"))
        let expired = GrokDesktopHook.pending(home: home.path, now: Date().addingTimeInterval(8 * 86400))
        XCTAssertEqual(expired.expired.count, 1)
        XCTAssertEqual(GrokDesktopHook.acknowledge(expired, home: home.path), 1)
        XCTAssertEqual(GrokDesktopHook.acknowledge(expired, home: home.path), 0)
        XCTAssertEqual(GrokDesktopHook.pending(home: home.path).next, 0)
    }

    func testPrivacyAfterSnapshotRollsBack() async throws {
        try enable()
        try invoke(payload())
        let ledger = try UsageEventLedger(url: base.appendingPathComponent("ledger.sqlite3"))
        let epoch = GrokDesktopHook.epoch(home.path)
        let record = try XCTUnwrap(GrokDesktopHook.pending(home: home.path).records.first)
        let rows = [PricedUsageEvent(event: record.turn.event(at: record.date), costUSD: nil)]
        let operation = try XCTUnwrap(GrokDesktopHook.beginPrivacy(home: home.path))
        let current = GrokDesktopHook.epoch(home.path)
        XCTAssertThrowsError(try GrokDesktopHook.commit(home: home.path, epoch: current) { XCTFail() })
        for phase in 0...2 {
            if phase == 1 { XCTAssertTrue(GrokDesktopHook.erase(home: home.path)) }
            if phase == 2 {
                XCTAssertTrue(GrokDesktopHook.finishPrivacy(home: home.path, operation: operation) {
                    (try? self.enable()) != nil
                })
            }
            do {
                _ = try await ledger.reconcileGrokDesktop(rows, home: home.path, epoch: phase == 0 ? current : epoch,
                                                           now: Date(), cutoff: nil, version: 1)
                XCTFail("stale commit")
            } catch is CancellationError {}
        }
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: Date()))
        XCTAssertEqual(summary.requests, 0)
    }

    func testPrivacyOperationFencesStaleResumeAndRecoversInterruptedClear() throws {
        try enable()
        try invoke(payload("before"))
        let first = try XCTUnwrap(GrokDesktopHook.beginPrivacy(home: home.path))
        // Disk still says false. Only the current operation may reopen.
        let second = try XCTUnwrap(GrokDesktopHook.beginPrivacy(home: home.path))
        XCTAssertFalse(GrokDesktopHook.finishPrivacy(home: home.path, operation: first) {
            XCTFail("stale operation wrote settings")
            return true
        })
        XCTAssertTrue(GrokDesktopHook.erase(home: home.path, onlyWhilePrivate: true))
        XCTAssertFalse(GrokDesktopHook.finishPrivacy(home: home.path, operation: second) { false })
        try invoke(payload("after-failed-settings"))
        XCTAssertTrue(GrokDesktopHook.pending(home: home.path).records.isEmpty)
        // Simulate a crash after saving false but before removing the marker.
        try enable()
        XCTAssertEqual(GrokDesktopHook.privacyRecoveryPending(home: home.path), .pending(second.cleanup))
        try invoke(payload("after-saved-settings-before-release"))
        XCTAssertTrue(GrokDesktopHook.pending(home: home.path).records.isEmpty)
        XCTAssertTrue(GrokDesktopHook.finishPrivacy(home: home.path, operation: second) { true })
        try invoke(payload("first-after-release"))
        XCTAssertFalse(GrokDesktopHook.erase(home: home.path, onlyWhilePrivate: true))
        XCTAssertEqual(GrokDesktopHook.pending(home: home.path).records.map(\.turn.generation_id),
                       ["first-after-release"])
    }

    func testUnreadablePrivacyInputsBlockCollectionWithoutErasingInbox() throws {
        try enable()
        try invoke(payload("saved"))
        let inbox = base.appendingPathComponent(GrokDesktopHook.file)
        for name in [GrokDesktopHook.privacyMarker, GrokDesktopHook.privacyAuthority, "settings.json"] {
            let file = base.appendingPathComponent(name)
            let original = try? Data(contentsOf: file)
            try Data("invalid".utf8).write(to: file)
            try invoke(payload("blocked"))
            XCTAssertTrue(GrokDesktopHook.pending(home: home.path).records.isEmpty, name)
            XCTAssertFalse(GrokDesktopHook.erase(home: home.path, onlyWhilePrivate: true), name)
            XCTAssertTrue(FileManager.default.fileExists(atPath: inbox.path), name)
            if let original { try original.write(to: file) }
            else { try FileManager.default.removeItem(at: file) }
        }
        XCTAssertEqual(GrokDesktopHook.pending(home: home.path).records.map(\.turn.generation_id), ["saved"])
    }

    @MainActor
    func testUnknownPrivacyRecoveryPreservesSettingsOnLaunchAndAdoption() async throws {
        try enable()
        let settingsURL = base.appendingPathComponent("settings.json")
        try Data("invalid".utf8).write(to: base.appendingPathComponent(GrokDesktopHook.privacyAuthority))
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let store = SettingsStore(userDefaults: defaults, settingsURL: settingsURL, privacyHome: home.path)
        XCTAssertEqual(store.costPrivacyRecovery, .unknown)
        XCTAssertFalse(store.settings.costData.privacyModeEnabled)
        store.settings.costData.retentionDays = 90
        XCTAssertTrue(store.flush())
        var disk = try JSONDecoder().decode(AppSettings.self, from: Data(contentsOf: settingsURL))
        XCTAssertFalse(disk.costData.privacyModeEnabled)
        disk.costData.retentionDays = 30
        try JSONEncoder().encode(disk).write(to: settingsURL, options: .atomic)
        store.adoptExternalChange()
        XCTAssertEqual(store.settings.costData.retentionDays, 30)
        XCTAssertFalse(store.settings.costData.privacyModeEnabled)

        let cache = CostSnapshotCache(directory: base.appendingPathComponent("cost_snapshots"))
        await cache.save(.empty(tool: .gemini), retentionDays: 30)
        let service = CostUsageService(homeDirectory: home.path, costDataSettingsProvider: { store.settings.costData },
                                       initialSnapshots: [:])
        await service.hydratePersistedSnapshots()
        await service.applyCostDataSettings()
        XCTAssertTrue(service.isCostCollectionPaused)
        XCTAssertTrue(service.privacyCleanupFailed)
        XCTAssertTrue(service.snapshots.isEmpty)
        let preserved = await cache.load(tool: .gemini, retentionDays: 30)
        XCTAssertNotNil(preserved)

        // The next successful observation unpauses and hydrates normally.
        try UUID().uuidString.write(to: base.appendingPathComponent(GrokDesktopHook.privacyAuthority),
                                    atomically: false, encoding: .utf8)
        await service.hydratePersistedSnapshots()
        XCTAssertFalse(service.isCostCollectionPaused)
        XCTAssertFalse(service.privacyCleanupFailed)
        XCTAssertNotNil(service.snapshots[.gemini])
    }

    @MainActor
    func testResumedDataSurvivesPrivacyCleanupPausedAfterInbox() async throws {
        try enable()
        try invoke(payload("before"))
        let operation = try XCTUnwrap(GrokDesktopHook.beginPrivacy(home: home.path))
        let openSettings = try Data(contentsOf: base.appendingPathComponent("settings.json"))
        try enable(privacy: true)
        let ledgerURL = base.appendingPathComponent("ledger.sqlite3")
        let ledger = try UsageEventLedger(url: ledgerURL)
        let historyURL = base.appendingPathComponent("cost_history.json")
        let history = CostHistoryStore(fileURL: historyURL)
        let cache = CostSnapshotCache(directory: base.appendingPathComponent("cost_snapshots"))
        let witness = base.appendingPathComponent("scan-cache-gemini.seen")
        let scanCache = base.appendingPathComponent("scan_cache", isDirectory: true)
        let scanFile = scanCache.appendingPathComponent("new-scan")
        var settings = CostDataSettings.default
        settings.privacyModeEnabled = true
        let service = CostUsageService(homeDirectory: home.path, costDataSettingsProvider: { settings },
                                       usageLedger: ledger, initialSnapshots: [:])
        let now = Date()
        service.didErasePrivateInbox = {
            XCTAssertFalse(FileManager.default.fileExists(atPath: self.base.appendingPathComponent(GrokDesktopHook.file).path))
            // Resume in a separate process, through the same durable lock
            // and generation protocol as the app.
            let incoming = self.base.appendingPathComponent("resumed-settings.json")
            try openSettings.write(to: incoming)
            let peer = Process()
            peer.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            peer.arguments = [
                "python3", "-c",
                """
                import fcntl, os, sys, uuid
                authority, marker, incoming, settings, cache, scan = sys.argv[1:]
                with open(authority, "r+b") as fd:
                    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    os.replace(incoming, settings)
                    fd.write(str(uuid.uuid4()).upper().encode("ascii"))
                    fd.truncate()
                    fd.flush()
                    os.fsync(fd.fileno())
                    os.unlink(marker)
                os.mkdir(cache)
                with open(scan, "wb") as sample:
                    sample.write(b"new scan")
                """,
                self.base.appendingPathComponent(GrokDesktopHook.privacyAuthority).path,
                self.base.appendingPathComponent(GrokDesktopHook.privacyMarker).path,
                incoming.path, self.base.appendingPathComponent("settings.json").path,
                scanCache.path, scanFile.path
            ]
            try peer.run()
            peer.waitUntilExit()
            XCTAssertEqual(peer.terminationStatus, 0)
            let peerLedger = try UsageEventLedger(url: ledgerURL)
            let priced = PricedUsageEvent(event: try self.turn("resumed-ledger").event(at: now), costUSD: 0.01)
            _ = try await peerLedger.reconcileGrokDesktop([priced], home: self.home.path,
                epoch: GrokDesktopHook.epoch(self.home.path), now: now, cutoff: nil, version: 1)
            try self.invoke(self.payload("resumed-inbox"))
            await history.mergeSeries([DailyCostPoint(date: now, costUSD: 1, totalTokens: 7)], tool: .gemini)
            await history.flushPendingWrites()
            await cache.save(CostSnapshot.empty(tool: .gemini))
            try Data().write(to: witness)
        }

        let cleared = await service.clearPrivateCostData(operation: operation.cleanup)
        XCTAssertFalse(cleared)
        let snapshot = await cache.load(tool: .gemini)
        XCTAssertNotNil(snapshot)
        XCTAssertTrue(FileManager.default.fileExists(atPath: historyURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: scanFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: witness.path))
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
        XCTAssertEqual(summary.requests, 1)
        XCTAssertEqual(GrokDesktopHook.pending(home: home.path).records.map(\.turn.generation_id), ["resumed-inbox"])
    }

    @MainActor
    func testLegacySettingsKeepCostCollectionAvailable() async throws {
        let url = base.appendingPathComponent("settings.json")
        let cache = CostSnapshotCache(directory: base.appendingPathComponent("cost_snapshots"))
        await cache.save(.empty(tool: .gemini))
        let service = CostUsageService(homeDirectory: home.path, initialSnapshots: [:])
        for json in ["{}", #"{"costData":{}}"#] {
            try Data(json.utf8).write(to: url)
            await service.hydratePersistedSnapshots()
            XCTAssertFalse(service.isCostCollectionPaused, json)
            XCTAssertFalse(service.privacyCleanupFailed, json)
            XCTAssertNotNil(service.snapshots[.gemini], json)
        }
        try Data(#"{"costData":{"privacyModeEnabled":"invalid"}}"#.utf8).write(to: url)
        await service.hydratePersistedSnapshots()
        XCTAssertTrue(service.isCostCollectionPaused)
        XCTAssertTrue(service.privacyCleanupFailed)
    }

    @MainActor
    func testConsentContentionPreservesSnapshotsAndErrorState() async throws {
        try enable()
        try invoke(payload())
        let authority = base.appendingPathComponent(GrokDesktopHook.privacyAuthority)
        let fd = open(authority.path, O_RDWR)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        let service = CostUsageService(homeDirectory: home.path, initialSnapshots: [.gemini: .empty(tool: .gemini)])

        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        XCTAssertTrue(service.updatePrivacyRecovery())
        XCTAssertNotNil(service.snapshots[.gemini])
        XCTAssertFalse(service.privacyCleanupFailed)

        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        let deadline = ContinuousClock.now + .seconds(2)
        while service.isCostCollectionPaused && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertFalse(service.isCostCollectionPaused)
        XCTAssertNotNil(service.snapshot(for: .gemini))
    }

    @MainActor
    func testStartingPrivacyHidesPublishedCostsWhileWaitingForConsentLock() async throws {
        try enable()
        try invoke(payload())
        let authority = base.appendingPathComponent(GrokDesktopHook.privacyAuthority)
        let fd = open(authority.path, O_RDWR)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_SH), 0)
        let service = CostUsageService(homeDirectory: home.path, initialSnapshots: [.gemini: .empty(tool: .gemini)])
        let homePath = home.path
        let transition = Task.detached { GrokDesktopHook.beginPrivacy(home: homePath) }
        let deadline = ContinuousClock.now + .seconds(2)
        while !service.updatePrivacyRecovery() && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(service.isCostCollectionPaused)
        XCTAssertTrue(service.snapshots.isEmpty)
        XCTAssertFalse(service.privacyCleanupFailed)
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        let operation = await transition.value
        XCTAssertNotNil(operation)
    }

    func testInterruptedResumeRequiresAnExplicitFreshTicket() throws {
        try enable()
        try invoke(payload("before"))
        let original = try XCTUnwrap(GrokDesktopHook.beginPrivacy(home: home.path))
        let authority = base.appendingPathComponent(GrokDesktopHook.privacyAuthority)
        try UUID().uuidString.write(to: authority, atomically: false, encoding: .utf8)
        let recovery = GrokDesktopHook.privacyRecoveryPending(home: home.path)
        XCTAssertEqual(recovery, .interruptedResume)
        XCTAssertNil(recovery.cleanupOperation)
        XCTAssertFalse(GrokDesktopHook.erase(home: home.path, privacyOperation: original.cleanup))
        XCTAssertTrue(FileManager.default.fileExists(atPath: base.appendingPathComponent(GrokDesktopHook.file).path))
        let replacement = try XCTUnwrap(GrokDesktopHook.beginPrivacy(home: home.path))
        XCTAssertTrue(GrokDesktopHook.erase(home: home.path, privacyOperation: replacement.cleanup))
        XCTAssertTrue(GrokDesktopHook.finishPrivacy(home: home.path, operation: replacement) { true })
        try invoke(payload("resumed"))
        XCTAssertEqual(GrokDesktopHook.pending(home: home.path).records.map(\.turn.generation_id), ["resumed"])
    }

    @MainActor
    func testPrivacyClearRetriesTransientConsentContention() async throws {
        try enable()
        try invoke(payload())
        let operation = try XCTUnwrap(GrokDesktopHook.beginPrivacy(home: home.path))
        let cache = CostSnapshotCache(directory: base.appendingPathComponent("cost_snapshots"))
        await cache.save(.empty(tool: .gemini))
        let service = CostUsageService(homeDirectory: home.path, initialSnapshots: [:])
        service.didErasePrivateInbox = {
            let fd = open(self.base.appendingPathComponent(GrokDesktopHook.privacyAuthority).path, O_RDWR)
            guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                close(fd)
                throw CocoaError(.fileLocking)
            }
            Task {
                try? await Task.sleep(for: .milliseconds(80))
                close(fd)
            }
        }
        let cleared = await service.clearPrivateCostData(operation: operation.cleanup)
        XCTAssertTrue(cleared)
        XCTAssertFalse(service.privacyCleanupFailed)
        let removed = await cache.load(tool: .gemini)
        XCTAssertNil(removed)
    }

    @MainActor
    func testOnlyVerifiedRevocationCanRecoverMissingPrivacyMarker() async throws {
        try enable()
        try invoke(payload("before"))
        try enable(privacy: true)
        var settings = CostDataSettings(privacyModeEnabled: true)
        let service = CostUsageService(homeDirectory: home.path, costDataSettingsProvider: { settings },
                                       initialSnapshots: [:])
        let authority = base.appendingPathComponent(GrokDesktopHook.privacyAuthority)
        let marker = base.appendingPathComponent(GrokDesktopHook.privacyMarker)
        let inbox = base.appendingPathComponent(GrokDesktopHook.file)
        await service.applyCostDataSettings()
        XCTAssertTrue(FileManager.default.fileExists(atPath: inbox.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))

        // A crashed writer revoked the authority durably before it could
        // install the marker or save the privacy setting.
        try enable()
        settings.privacyModeEnabled = false
        try Data().write(to: authority)
        await service.applyCostDataSettings()
        XCTAssertTrue(service.isCostCollectionPaused)
        XCTAssertFalse(service.privacyCleanupFailed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: inbox.path))
        XCTAssertNotNil(GrokDesktopHook.privacyRecoveryPending(home: home.path).cleanupOperation)
    }

    func testFinalDrainWaitsForProducerThatAlreadySawConsent() throws {
        try enable()
        try invoke(payload())
        let authority = base.appendingPathComponent(GrokDesktopHook.privacyAuthority)
        let producer = open(authority.path, O_RDWR)
        XCTAssertGreaterThanOrEqual(producer, 0)
        defer { close(producer) }
        XCTAssertEqual(flock(producer, LOCK_SH), 0)
        var settings = AppSettings.default
        settings.grokDesktopHookEnabled = true
        settings.grokDesktopHookDrainPending = true
        try JSONEncoder().encode(settings).write(to: base.appendingPathComponent("settings.json"), options: .atomic)
        XCTAssertFalse(GrokDesktopHook.pending(home: home.path).complete)
        XCTAssertEqual(flock(producer, LOCK_UN), 0)
        let page = GrokDesktopHook.pending(home: home.path)
        XCTAssertTrue(page.complete)
        XCTAssertEqual(page.records.map(\.turn.generation_id), ["turn"])
    }

    func testMarkerFailureRevokesPreviouslyValidConsent() throws {
        try enable()
        try invoke(payload("before"))
        let epoch = GrokDesktopHook.epoch(home.path)
        let marker = base.appendingPathComponent(GrokDesktopHook.privacyMarker)
        try FileManager.default.createDirectory(at: marker, withIntermediateDirectories: false)
        let fd = open(base.path, O_DIRECTORY | O_RDONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(flock(fd, LOCK_EX), 0)
        XCTAssertNil(GrokDesktopHook.beginPrivacy(home: home.path))
        XCTAssertEqual(flock(fd, LOCK_UN), 0)
        try FileManager.default.removeItem(at: marker)
        let authority = base.appendingPathComponent(GrokDesktopHook.privacyAuthority)
        XCTAssertEqual(try Data(contentsOf: authority).count, 0)
        try invoke(payload("after-marker-failure"))
        XCTAssertTrue(GrokDesktopHook.pending(home: home.path).records.isEmpty)
        XCTAssertThrowsError(try GrokDesktopHook.commit(home: home.path, epoch: epoch) { XCTFail() })
        XCTAssertEqual(GrokDesktopHook.privacyRecoveryPending(home: home.path), .failedTransition)
        let retry = try XCTUnwrap(GrokDesktopHook.beginPrivacy(home: home.path))
        XCTAssertTrue(GrokDesktopHook.erase(home: home.path, onlyWhilePrivate: true))
        XCTAssertTrue(GrokDesktopHook.finishPrivacy(home: home.path, operation: retry) { true })
        try invoke(payload("after-retry"))
        XCTAssertEqual(GrokDesktopHook.pending(home: home.path).records.map(\.turn.generation_id), ["after-retry"])
    }

    func testCapacityCompactionAndRevisionAck() throws {
        try enable()
        let first = Date().addingTimeInterval(-120)
        GrokDesktopHook.append(try turn(), home: home.path, date: first, maximum: 1)
        let old = GrokDesktopHook.pending(home: home.path)
        GrokDesktopHook.append(try turn(), home: home.path, maximum: 1)
        GrokDesktopHook.acknowledge(old, home: home.path)
        XCTAssertFalse(GrokDesktopHook.truncated(home: home.path))
        GrokDesktopHook.append(try turn("other"), home: home.path, maximum: 1)
        XCTAssertTrue(GrokDesktopHook.truncated(home: home.path))
        let row = try XCTUnwrap(GrokDesktopHook.pending(home: home.path).records.first)
        XCTAssertEqual(row.date.timeIntervalSince1970, first.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertEqual(row.turn.generation_id, "turn")
        GrokDesktopHook.acknowledge(GrokDesktopHook.pending(home: home.path), home: home.path)
        XCTAssertFalse(GrokDesktopHook.truncated(home: home.path))
    }

    func testBusyDatabaseDoesNotExhaustTheLegacyReserveLimit() throws {
        try enable()
        try invoke(payload())
        let db = try XCTUnwrap(TimelineSQLite(url: base.appendingPathComponent(GrokDesktopHook.file)))
        XCTAssertTrue(db.exec("BEGIN EXCLUSIVE"))
        for i in 0...64 { try invoke(payload(String(i))) }
        XCTAssertTrue(db.exec("ROLLBACK"))
        db.close()
        let page = GrokDesktopHook.pending(home: home.path)
        XCTAssertEqual(page.records.count, 66)
        XCTAssertFalse(GrokDesktopHook.truncated(home: home.path))
        GrokDesktopHook.acknowledge(page, home: home.path)
        XCTAssertFalse(GrokDesktopHook.truncated(home: home.path))
    }

    func testDamagedInboxQuarantineAndTemporaryReplay() throws {
        try enable()
        let file = GrokDesktopHook.file
        let url = base.appendingPathComponent(file)
        for _ in 0..<5 {
            try Data("bad database".utf8).write(to: url)
            try invoke(payload())
            let slot = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix(file + ".queued-") })
            try FileManager.default.moveItem(at: slot, to: base.appendingPathComponent(file + ".tmp-" + UUID().uuidString))
            let partial = base.appendingPathComponent(file + ".tmp-" + UUID().uuidString)
            try Data("{".utf8).write(to: partial)
            let page = GrokDesktopHook.pending(home: home.path)
            XCTAssertTrue(page.recovered)
            XCTAssertEqual(page.records.count, 1)
            XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))
            let db = try XCTUnwrap(TimelineSQLite(url: url))
            XCTAssertEqual(db.userVersion, 1)
            db.close()
        }
        let files = try FileManager.default.contentsOfDirectory(atPath: base.path)
        XCTAssertEqual(files.filter { $0.hasPrefix(file + ".bad-") }.count, 3)
        GrokDesktopHook.erase(home: home.path)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: base.path).contains { $0.hasPrefix(file) })
    }

    func testRefreshQueueKeepsLastToggleAcrossPassiveRefreshes() {
        for last in [false, true] {
            var queue = GrokHookRefreshQueue()
            XCTAssertTrue(queue.begin(offer: false, request: nil))
            XCTAssertFalse(queue.begin(offer: false, request: !last))
            XCTAssertFalse(queue.begin(offer: false, request: last))
            XCTAssertFalse(queue.begin(offer: true, request: nil))
            let retry = queue.finish()
            XCTAssertEqual(retry?.request, last)
            XCTAssertEqual(retry?.offer, true)
            XCTAssertTrue(queue.begin(offer: true, request: last))
            XCTAssertNil(queue.finish())
        }
    }

    func testFailedDisableRetriesVerifiedStopsAndRejectsNewOnes() async throws {
        try enable()
        try invoke(payload())
        let url = base.appendingPathComponent("ledger.sqlite3")
        let ledger = try UsageEventLedger(url: url)
        let db = try XCTUnwrap(TimelineSQLite(url: url))
        defer { db.close() }
        XCTAssertTrue(db.exec("""
            CREATE TRIGGER fail_drain BEFORE INSERT ON grok_desktop_receipts
            BEGIN SELECT RAISE(ABORT, 'synthetic failure'); END
            """))
        var settings = AppSettings.default
        settings.grokDesktopHookEnabled = true
        settings.grokDesktopHookDrainPending = true
        try JSONEncoder().encode(settings).write(to: base.appendingPathComponent("settings.json"))
        XCTAssertTrue(GrokDesktopHook.drainPending(home: home.path))
        let done = await CostUsageScanner.drainBeforeDisabling(home: home.path, ledger: ledger, retentionDays: 30)
        XCTAssertFalse(done)
        try invoke(payload("after-disable"))
        let later = Date().addingTimeInterval(8 * 86400)
        XCTAssertEqual(GrokDesktopHook.pending(home: home.path, now: later).records.map { $0.turn.generation_id }, ["turn"])
        XCTAssertTrue(db.exec("DROP TRIGGER fail_drain"))
        let scan = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, now: later, eventSink: ledger)
        XCTAssertEqual(scan?.allTimeTokens, 100737)
        let retried = await CostUsageScanner.drainBeforeDisabling(home: home.path, ledger: ledger, retentionDays: 30)
        XCTAssertTrue(retried)
        XCTAssertEqual(GrokDesktopHook.pending(home: home.path).next, 0)
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: Date()))
        XCTAssertEqual(summary.requests, 1)
    }

    func testPrivacyErasesPendingDrain() throws {
        try enable()
        try invoke(payload())
        var settings = AppSettings.default
        settings.grokDesktopHookEnabled = true
        settings.grokDesktopHookDrainPending = true
        settings.costData.privacyModeEnabled = true
        try JSONEncoder().encode(settings).write(to: base.appendingPathComponent("settings.json"))
        XCTAssertFalse(GrokDesktopHook.drainPending(home: home.path))
        GrokDesktopHook.erase(home: home.path)
        try enable()
        XCTAssertEqual(GrokDesktopHook.pending(home: home.path).next, 0)
    }

    func testDesktopRepricingMovesSavedShareExactlyOnce() async throws {
        try enable()
        let ledger = try UsageEventLedger(url: base.appendingPathComponent("ledger.sqlite3"))
        let file = base.appendingPathComponent("cost_history.json")
        let history = CostHistoryStore(fileURL: file)
        let now = Date()
        await history.mergeSeries([DailyCostPoint(date: now, costUSD: 8, totalTokens: 999)], tool: .grok)
        var stop = try turn()
        stop.model_id = "grok-build"
        let row = PricedUsageEvent(event: stop.event(at: now), costUSD: 0.001)
        _ = try await ledger.reconcileGrokDesktop([row], home: home.path, epoch: GrokDesktopHook.epoch(home.path),
                                                  now: now, cutoff: nil, version: 1)
        let initial = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, now: now, eventSink: ledger)
        let before = await history.mergeAndAugment(try XCTUnwrap(initial))
        XCTAssertEqual(before.allTimeCostUSD, 8.001, accuracy: 1e-9)
        let changes = try await ledger.repriceForPricingRevision("synthetic-rate")
        let change = try XCTUnwrap(changes?.first)
        XCTAssertGreaterThan(change.deltaUSD, 0)
        XCTAssertEqual(change.grokDesktopDeltaUSD, change.deltaUSD)
        _ = await history.applyPricingRevision([change])
        await history.flushPendingWrites()
        let reopened = CostHistoryStore(fileURL: file)
        for _ in 0..<2 {
            let scan = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, now: now, eventSink: ledger)
            let saved = await reopened.mergeAndAugment(try XCTUnwrap(scan))
            XCTAssertEqual(saved.allTimeCostUSD, 8.001 + change.deltaUSD, accuracy: 1e-9)
        }
    }

    func testCompleteScanPreservesHistoryOnlyCLI() async throws {
        try await exerciseHistory(partial: false, crossingMidnight: false)
    }

    func testPartialScanPreservesHistoryOnlyCLI() async throws {
        try await exerciseHistory(partial: true, crossingMidnight: false)
    }

    func testCompleteScanWithdrawsAbsentDesktopDayAcrossMidnight() async throws {
        try await exerciseHistory(partial: false, crossingMidnight: true)
    }

    func testPartialScanWithdrawsAbsentDesktopDayAcrossMidnight() async throws {
        try await exerciseHistory(partial: true, crossingMidnight: true)
    }

    private func exerciseHistory(partial: Bool, crossingMidnight: Bool) async throws {
        try enable()
        let now = Date()
        let day = Calendar.current.startOfDay(for: now)
        let original = crossingMidnight ? Calendar.current.date(byAdding: .day, value: -1, to: day)! : day
        let file = base.appendingPathComponent("cost_history.json")
        let seed = CostHistoryStore(fileURL: file)
        if !crossingMidnight {
            await seed.mergeSeries([DailyCostPoint(date: original, costUSD: 8, totalTokens: 999)], tool: .grok)
            await seed.flushPendingWrites()
        }
        let host = home.appendingPathComponent(".grok/agent-host/sessions")
        let cli = host.appendingPathComponent("desktop/usage.json")
        try FileManager.default.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
        if partial {
            let bad = host.appendingPathComponent("broken")
            try FileManager.default.createDirectory(at: bad, withIntermediateDirectories: true)
            try Data("{".utf8).write(to: bad.appendingPathComponent("usage.json"))
        }
        let ledger = try UsageEventLedger(url: base.appendingPathComponent("ledger.sqlite3"))
        var stop = try turn()
        stop.model_id = "grok-build"
        GrokDesktopHook.append(stop, home: home.path, date: original)
        for phase in 0...3 {
            if phase == 2 {
                let stamp = ISO8601DateFormatter().string(from: now)
                try Data(#"""
                {"sessionId":"desktop","turns":[{"turnId":"turn","endedAt":"\#(stamp)",
                 "primaryModelId":"grok-build","inputTokens":50,"outputTokens":10}]}
                """#.utf8).write(to: cli)
            }
            let result = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, now: now, eventSink: ledger)
            let scan = try XCTUnwrap(result)
            XCTAssertEqual(scan.scanCoverage?.isComplete, !partial)
            let share = try XCTUnwrap(scan.scanCoverage?.grokDesktopShares[original])
            XCTAssertEqual(share.totalTokens, phase < 2 ? 100737 : 0)
            if phase < 2 { XCTAssertGreaterThan(share.costUSD, 0) }
            let history = CostHistoryStore(fileURL: file)
            let saved = await history.mergeAndAugment(scan)
            await history.flushPendingWrites()
            if crossingMidnight {
                XCTAssertEqual(saved.dailyHistory.map(\.date), [phase < 2 ? original : day])
                XCTAssertEqual(saved.allTimeTokens, phase < 2 ? 100737 : 60)
            } else {
                XCTAssertEqual(saved.allTimeTokens - share.totalTokens, 999)
                XCTAssertEqual(saved.allTimeCostUSD - share.costUSD, 8, accuracy: 1e-9)
            }
        }
    }

    func testDisableDrainsVerifiedAndExpiresSealedAfterSevenDays() async throws {
        try enable()
        try invoke(payload())
        try invoke(Data(String(decoding: payload("later"), as: UTF8.self).replacingOccurrences(of: "desktop", with: "other").utf8))
        let ledger = try UsageEventLedger(url: base.appendingPathComponent("ledger.sqlite3"))
        await CostUsageScanner.drainBeforeDisabling(home: home.path, ledger: ledger, retentionDays: 30)
        try JSONEncoder().encode(AppSettings.default).write(to: base.appendingPathComponent("settings.json"))
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: Date()))
        XCTAssertEqual(summary.requests, 1)
        XCTAssertGreaterThan(GrokDesktopHook.pending(home: home.path).next, 0)
        _ = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path,
                                        now: Date().addingTimeInterval(8 * 86400), eventSink: ledger)
        XCTAssertEqual(GrokDesktopHook.pending(home: home.path).next, 0)
    }

    func testUpgradeBackfillsUnreadableCLIAndProtectsPartialHistory() async throws {
        try enable()
        let url = base.appendingPathComponent("ledger.sqlite3")
        let ledger = try UsageEventLedger(url: url)
        let cli = home.appendingPathComponent(".grok/agent-host/sessions/desktop/usage.json")
        try FileManager.default.createDirectory(at: cli.deletingLastPathComponent(), withIntermediateDirectories: true)
        let now = Date()
        let stamp = ISO8601DateFormatter().string(from: now)
        try Data(#"""
        {"sessionId":"desktop","turns":[{"turnId":"turn","endedAt":"\#(stamp)",
         "primaryModelId":"grok-build","inputTokens":50,"outputTokens":10}]}
        """#.utf8).write(to: cli)
        _ = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, now: now, eventSink: ledger)
        let db = try XCTUnwrap(TimelineSQLite(url: url))
        XCTAssertTrue(db.exec("DELETE FROM grok_cli_turns; DELETE FROM ledger_meta WHERE key='grok_cli_backfill'"))
        db.close()
        try Data("{".utf8).write(to: cli)
        try invoke(payload())
        let scan = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, now: now, eventSink: ledger)
        let snapshot = try XCTUnwrap(scan)
        XCTAssertEqual(snapshot.scanCoverage?.isComplete, false)
        XCTAssertEqual(snapshot.allTimeTokens, 60)
        let history = CostHistoryStore(fileURL: base.appendingPathComponent("history.json"))
        await history.mergeSeries([DailyCostPoint(date: now, costUSD: 8, totalTokens: 999)], tool: .grok)
        let merged = await history.mergeAndAugment(snapshot)
        XCTAssertEqual(merged.dailyHistory.map(\.totalTokens).reduce(0, +), 999)
        XCTAssertEqual(merged.dailyHistory.map(\.costUSD).reduce(0, +), 8)
        try invoke(payload("distinct"))
        for _ in 0..<2 {
            let partial = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, now: now, eventSink: ledger)
            let saved = await history.mergeAndAugment(try XCTUnwrap(partial))
            XCTAssertEqual(saved.allTimeTokens, 999 + 100737)
            XCTAssertEqual(saved.allTimeCostUSD, 8)
        }
    }

    func testPagedDrainAcrossUnverifiedPrefix() async throws {
        try enable([])
        for i in 0..<256 { GrokDesktopHook.append(try turn(String(i)), home: home.path) }
        let first = GrokDesktopHook.pending(home: home.path)
        XCTAssertTrue(first.records.isEmpty)
        XCTAssertGreaterThan(first.next, 0)
        try enable(["other"])
        try invoke(Data(String(decoding: payload(), as: UTF8.self).replacingOccurrences(of: "desktop", with: "other").utf8))
        let ledger = try UsageEventLedger(url: base.appendingPathComponent("ledger.sqlite3"))
        let partial = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        XCTAssertEqual(partial?.allTimeTokens, 100737)
        try enable()
        let all = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        XCTAssertEqual(all?.allTimeTokens, 257 * 100737)
        XCTAssertEqual(GrokDesktopHook.pending(home: home.path).next, 0)
    }

    func testCommittedDrainAndDisjointHistory() async throws {
        try enable()
        let ledger = try UsageEventLedger(url: base.appendingPathComponent("ledger.sqlite3"))
        let history = CostHistoryStore(fileURL: base.appendingPathComponent("history.json"))
        try invoke(payload("a"))
        let read = GrokDesktopHook.pending(home: home.path)
        try invoke(payload("a"))
        try invoke(payload("b"))
        GrokDesktopHook.acknowledge(read, home: home.path)
        for expected in [201474, 302211] {
            if expected == 302211 { try invoke(payload("c")) }
            let scan = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
            let merged = await history.mergeAndAugment(try XCTUnwrap(scan))
            XCTAssertEqual(merged.allTimeTokens, expected)
            XCTAssertEqual(merged.dailyHistory.map(\.totalTokens).reduce(0, +), expected)
            XCTAssertTrue(GrokDesktopHook.pending(home: home.path).records.isEmpty)
        }
    }

    func testFollowUpLastStopAndCrossDayReplay() async throws {
        try enable()
        let ledger = try UsageEventLedger(url: base.appendingPathComponent("ledger.sqlite3"))
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: Date())!
        GrokDesktopHook.append(try turn(), home: home.path, date: yesterday)
        _ = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        try invoke(payload())
        try invoke(Data(String(decoding: payload(), as: UTF8.self)
            .replacingOccurrences(of: "839", with: "9")
            .replacingOccurrences(of: "\"loop_count\":1", with: "\"loop_count\":2").utf8))
        let result = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        XCTAssertEqual(result?.allTimeTokens, 99907)
        try invoke(payload())
        let stale = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        XCTAssertEqual(stale?.allTimeTokens, 99907)
        XCTAssertEqual(result?.dailyHistory.first(where: { Calendar.current.isDate($0.date, inSameDayAs: yesterday) })?.totalTokens, 99907)
    }

    func testFoldedReplayAndLateCLIOnlyReplaceMatchingTurn() async throws {
        try enable()
        let ledger = try UsageEventLedger(url: base.appendingPathComponent("ledger.sqlite3"))
        let now = Date()
        let old = Calendar.current.date(byAdding: .day, value: -4, to: now)!
        for id in ["a", "b"] { GrokDesktopHook.append(try turn(id), home: home.path, date: old) }
        _ = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        try await ledger.rollupAndPrune(now: now, detailDays: 1, retentionDays: 30)
        try invoke(payload("b"))
        let cli = home.appendingPathComponent(".grok/agent-host/sessions/desktop")
        try FileManager.default.createDirectory(at: cli, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: old)
        try Data(#"""
        {"sessionId":"desktop","turns":[{"turnId":"a","endedAt":"\#(stamp)",
         "primaryModelId":"grok-build","inputTokens":50,"outputTokens":10}]}
        """#.utf8).write(to: cli.appendingPathComponent("usage.json"))
        for _ in 0..<2 {
            let result = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
            XCTAssertEqual(result?.allTimeTokens, 100797)
            XCTAssertEqual(result?.todayTokens, 0)
        }
    }

    func testShareFloorRejectionKeepsDesktop() async throws {
        try enable()
        let url = base.appendingPathComponent("ledger.sqlite3")
        let ledger = try UsageEventLedger(url: url)
        let old = Date().addingTimeInterval(-4 * 86400)
        GrokDesktopHook.append(try turn(), home: home.path, date: old)
        _ = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        try await ledger.rollupAndPrune(now: Date(), detailDays: 1, retentionDays: 30)
        let db = try XCTUnwrap(TimelineSQLite(url: url))
        defer { db.close() }
        XCTAssertTrue(db.exec("UPDATE ledger_meta SET value='2099-01-01' WHERE key='grok_share_floor'"))
        let cli = home.appendingPathComponent(".grok/agent-host/sessions/desktop")
        try FileManager.default.createDirectory(at: cli, withIntermediateDirectories: true)
        let stamp = ISO8601DateFormatter().string(from: old)
        try Data(#"""
        {"sessionId":"desktop","turns":[{"turnId":"turn","endedAt":"\#(stamp)",
         "primaryModelId":"grok-build","inputTokens":50,"outputTokens":10}]}
        """#.utf8).write(to: cli.appendingPathComponent("usage.json"))
        for _ in 0..<2 {
            let scan = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
            XCTAssertEqual(scan?.allTimeTokens, 100737)
        }
    }

    func testShellArgvAndAbsentExecutable() async throws {
        let path = home.appendingPathComponent("A ' $HOME ; $(false) & *.app")
        try FileManager.default.createSymbolicLink(atPath: path.path, withDestinationPath: "/bin/echo")
        let service = try AgentLibraryService(homeDirectory: home, desktopExecutable: path.path)
        let plan = try await service.desktopPlan()
        let command = try XCTUnwrap(plan.items.first?.command)
        for expected in ["--cursor-hook\n", "{}\n"] {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", command]
            let pipe = Pipe()
            process.standardOutput = pipe
            try process.run()
            process.waitUntilExit()
            XCTAssertEqual(process.terminationStatus, 0)
            XCTAssertEqual(pipe.fileHandleForReading.readDataToEndOfFile(), Data(expected.utf8))
            if expected != "{}\n" { try FileManager.default.removeItem(at: path) }
        }
    }

    func testByteIdenticalReplacementCanWithdrawAndConfirmReuse() async throws {
        let service = try AgentLibraryService(homeDirectory: home, desktopExecutable: "/bin/sh")
        _ = try await service.applyHookPlan(service.desktopPlan())
        let file = home.appendingPathComponent(".cursor/hooks.json")
        let copy = try Data(contentsOf: file)
        try copy.write(to: file, options: .atomic)
        let status = try await service.reconcileDesktopHook(enabled: false)
        XCTAssertEqual(status, .absent)
        XCTAssertNotEqual(try Data(contentsOf: file), copy)
        try copy.write(to: file, options: .atomic)
        let plan = try await service.desktopPlan()
        XCTAssertEqual(plan.items.first?.action, .reuse)
        _ = try await service.applyHookPlan(plan)
        let registered = try await service.reconcileDesktopHook(enabled: true)
        XCTAssertEqual(registered, .registered)
        XCTAssertEqual(try Data(contentsOf: file), copy)
        let released = try await service.reconcileDesktopHook(enabled: false)
        XCTAssertEqual(released, .absent)
    }

    func testAmbiguousCopyAndDevelopmentRelocation() async throws {
        let service = try AgentLibraryService(homeDirectory: home, desktopExecutable: "/bin/sh")
        let plan = try await service.desktopPlan()
        _ = try await service.applyHookPlan(plan)
        let url = home.appendingPathComponent(".cursor/hooks.json")
        let original = try Data(contentsOf: url)
        for path in ["/tmp/.build/Vibe Bar.app/VibeBar", "/tmp/VibeBar"] {
            let dev = try AgentLibraryService(homeDirectory: home, desktopExecutable: path)
            let status = try await dev.reconcileDesktopHook(enabled: true)
            XCTAssertEqual(status, .registered)
            XCTAssertEqual(try Data(contentsOf: url), original)
        }
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        let entries = try XCTUnwrap((json["hooks"] as? [String: Any])?["stop"] as? [Any])
        json["hooks"] = ["stop": entries + entries]
        let copied = try JSONSerialization.data(withJSONObject: json)
        try copied.write(to: url)
        let result = try await service.reconcileDesktopHook(enabled: false)
        XCTAssertEqual(result, .ambiguous)
        XCTAssertEqual(try Data(contentsOf: url), copied)
        json["hooks"] = ["stop": [["command": "edited"]] + entries]
        let changed = try JSONSerialization.data(withJSONObject: json)
        try changed.write(to: url)
        let released = try await service.reconcileDesktopHook(enabled: false)
        XCTAssertEqual(released, .absent)
        let remaining = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(remaining.contains("edited"))
        XCTAssertFalse(remaining.contains("--cursor-hook"))
        let after = try await service.reconcileDesktopHook(enabled: false)
        XCTAssertEqual(after, .absent)
    }

    func testMappingAndPortableGeneration() throws {
        let value = try turn()
        let inclusive = value.event(at: Date())
        let exclusive = value.event(at: Date(), inputIncludesCacheRead: false)
        XCTAssertEqual(inclusive.input, 29616)
        XCTAssertEqual(exclusive.input, 99888)
        XCTAssertEqual(inclusive.cache, 70282)
        XCTAssertEqual(inclusive.cacheCreation, 10)
        XCTAssertEqual(inclusive.sessionId, "desktop")
        XCTAssertEqual(inclusive.harness, .grokBuild)
        let id = try XCTUnwrap(SyncUsage.id(harness: "grokBuild", native: inclusive.nativeIdentity))
        XCTAssertEqual(id, SyncUsage.id(harness: "grokBuild", native: exclusive.nativeIdentity))
        XCTAssertEqual(id, SyncUsage.id(harness: "grokBuild", native: UsageNativeIdentity("event-model", "turn", "unknown-test")))
    }

    func testLegacyCLIStopAfterBackfill() async throws {
        try enable()
        let ledger = try UsageEventLedger(url: base.appendingPathComponent("ledger.sqlite3"))
        let now = Date()
        try await ledger.rollupAndPrune(now: now, detailDays: 30, retentionDays: 365)
        let cli = home.appendingPathComponent(".grok/sessions/%2Fsynthetic/desktop")
        try FileManager.default.createDirectory(at: cli, withIntermediateDirectories: true)
        let line = #"{"method":"session/update","params":{"_meta":{"eventId":"turn"},"sessionId":"desktop","update":{"sessionUpdate":"turn_completed","usage":{"inputTokens":50,"outputTokens":10}}},"timestamp":\#(Int(now.timeIntervalSince1970))}"#
        try Data(line.utf8).write(to: cli.appendingPathComponent("updates.jsonl"))
        let first = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        XCTAssertEqual(first?.allTimeTokens, 60)
        GrokDesktopHook.append(try turn(), home: home.path)
        let preview = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path)
        XCTAssertEqual(preview?.allTimeTokens, 60)
        let replay = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        XCTAssertEqual(replay?.allTimeTokens, 60)
        let summary = try await ledger.summary(UsageLedgerFixtures.wideFilter(around: now))
        XCTAssertEqual(summary.requests, 1)
    }

    func testLedgerIdempotenceUnpricedAndUnifiedCLI() async throws {
        try enable(["desktop", "cli"])
        let history = CostHistoryStore(fileURL: base.appendingPathComponent("history.json"))
        let ledger = try UsageEventLedger(url: base.appendingPathComponent("ledger.sqlite3"))
        GrokDesktopHook.append(try turn(), home: home.path)
        let filter = UsageLedgerFixtures.wideFilter(around: Date())
        for _ in 0..<2 {
            let snapshot = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
            XCTAssertEqual(snapshot?.allTimeTokens, 100737)
            let summary = try await ledger.summary(filter)
            XCTAssertEqual(summary.requests, 1)
            XCTAssertEqual(summary.unpricedRequests, 1)
            XCTAssertNil(summary.costMicros)
        }
        let session = SessionSummary(provider: .cursor, sessionID: "desktop", providerVariant: "grok-host:active",
                                     lastActiveAt: Date(), sourcePath: home.appendingPathComponent("missing").path)
        let stats = await SessionDetailStatsService.live(ledger: ledger).stats(for: session)
        XCTAssertEqual(stats?.totalTokens, 100737)
        let duplicate = String(decoding: payload("cli-turn"), as: UTF8.self)
            .replacingOccurrences(of: "desktop", with: "cli")
        GrokDesktopHook.append(try JSONDecoder().decode(GrokDesktopTurn.self, from: Data(duplicate.utf8)), home: home.path)
        let early = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        XCTAssertEqual(early?.allTimeTokens, 201474)
        let cli = home.appendingPathComponent(".grok/agent-host/sessions/cli")
        try FileManager.default.createDirectory(at: cli, withIntermediateDirectories: true)
        _ = await history.mergeAndAugment(try XCTUnwrap(early))
        for data in ["{", #"{"sessionId":"cli","turns":[]}"#] {
            try Data(data.utf8).write(to: cli.appendingPathComponent("usage.json"))
            let incomplete = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
            XCTAssertEqual(incomplete?.allTimeTokens, 201474)
        }
        let stamp = ISO8601DateFormatter().string(from: Date())
        try Data(#"""
        {"sessionId":"cli","turns":[{"turnId":"cli-turn","endedAt":"\#(stamp)",
         "primaryModelId":"grok-build","inputTokens":50,"outputTokens":10}]}
        """#.utf8).write(to: cli.appendingPathComponent("usage.json"))
        let broken = cli.deletingLastPathComponent().appendingPathComponent("unreadable")
        try FileManager.default.createDirectory(at: broken, withIntermediateDirectories: true)
        try Data("{".utf8).write(to: broken.appendingPathComponent("usage.json"))
        let snapshot = await CostUsageScanner.scan(tool: .grok, homeDirectory: home.path, eventSink: ledger)
        XCTAssertEqual(snapshot?.scanCoverage?.isComplete, false)
        XCTAssertEqual(snapshot?.allTimeTokens, 100797)
        let merged = await history.mergeAndAugment(try XCTUnwrap(snapshot))
        XCTAssertEqual(merged.dailyHistory.map(\.totalTokens).reduce(0, +), 100797)
        let summary = try await ledger.summary(filter)
        XCTAssertEqual(summary.requests, 2)
        XCTAssertEqual(summary.unpricedRequests, 1)
    }

    func testLibrarySharePreservesDesktopOwnership() async throws {
        let service = try AgentLibraryService(homeDirectory: home, desktopExecutable: "/bin/sh")
        _ = try await service.applyHookPlan(service.desktopPlan())
        let other = AgentHookDefinition(name: "notify", event: .native(.cursor, "stop"), command: "echo done", timeout: 5)
        let store = await service.hookLibraryInventory().storeRevision
        _ = try await service.saveHook(other, expectedStoreRevision: store, isNew: true)
        let plan = try await service.planHookShare(id: other.id, targets: [.cursor])
        let result = try await service.applyHookPlan(plan)
        XCTAssertEqual(result.changed, [.cursor])
        let registered = try await service.reconcileDesktopHook(enabled: true)
        XCTAssertEqual(registered, .registered)
        let off = try await service.reconcileDesktopHook(enabled: false)
        XCTAssertEqual(off, .absent)
        let text = try String(contentsOf: home.appendingPathComponent(".cursor/hooks.json"), encoding: .utf8)
        XCTAssertTrue(text.contains("echo done"))
        XCTAssertFalse(text.contains("--cursor-hook"))
    }

    func testOtherEntryEditAllowsRelocationAndWithdrawal() async throws {
        let url = home.appendingPathComponent(".cursor/hooks.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = #"{"version":1,"extra":42,"hooks":{"stop":[{"command":"theirs"}],"future":[]}}"#
        try Data(original.utf8).write(to: url)
        let service = try AgentLibraryService(homeDirectory: home, desktopExecutable: "/Old App/VibeBar")
        let plan = try await service.desktopPlan()
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), original)
        XCTAssertEqual(plan.items.first?.action, .add)
        let result = try await service.applyHookPlan(plan)
        XCTAssertEqual(result.backups.count, 1)
        let edited = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "theirs", with: "changed")
        try Data(edited.utf8).write(to: url, options: .atomic)
        let moved = try AgentLibraryService(homeDirectory: home, desktopExecutable: "/New App/VibeBar")
        let status = try await moved.reconcileDesktopHook(enabled: true)
        XCTAssertEqual(status, .registered)
        let content = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(content.contains("New App"))
        XCTAssertFalse(content.contains("Old App"))
        let off = try await moved.reconcileDesktopHook(enabled: false)
        XCTAssertEqual(off, .absent)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? NSDictionary,
                       try JSONSerialization.jsonObject(with: Data(original.replacingOccurrences(of: "theirs", with: "changed").utf8)) as? NSDictionary)
    }

    func testSymlinkAndStaleConfirmationFailClosed() async throws {
        let service = try AgentLibraryService(homeDirectory: home, desktopExecutable: "/App/VibeBar")
        let plan = try await service.desktopPlan()
        let url = home.appendingPathComponent(".cursor/hooks.json")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let target = home.appendingPathComponent("other.json")
        let original = Data(#"{"version":1}"#.utf8)
        try original.write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        do {
            _ = try await service.applyHookPlan(plan)
            XCTFail("stale plan accepted")
        } catch AgentLibraryError.confirmationMismatch {}
        let refused = try await service.desktopPlan()
        XCTAssertTrue(refused.items.isEmpty)
        XCTAssertEqual(try Data(contentsOf: target), original)
    }

    func testEditedEntryIsNeverRepairedOrRemoved() async throws {
        let service = try AgentLibraryService(homeDirectory: home, desktopExecutable: "/Old/VibeBar")
        let plan = try await service.desktopPlan()
        let url = home.appendingPathComponent(".cursor/hooks.json")
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        _ = try await service.applyHookPlan(plan)
        let changed = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: "Old", with: "User")
        try Data(changed.utf8).write(to: url)
        let state = try await service.reconcileDesktopHook(enabled: true)
        XCTAssertEqual(state, .invalid)
        _ = try await service.reconcileDesktopHook(enabled: false)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), changed)
    }
}
