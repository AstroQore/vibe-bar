import Foundation
import XCTest
@testable import VibeBarCore

final class SkillsTidyTests: XCTestCase {
    private let fm = FileManager.default

    private func path(_ home: SkillTestHome, _ app: SkillAppTarget, _ name: String) -> URL {
        home.appDirectory(app).appendingPathComponent(name, isDirectory: true)
    }

    @discardableResult
    private func copy(_ home: SkillTestHome, _ app: SkillAppTarget, _ name: String, _ files: [String: String] = [:]) throws -> URL {
        try home.makeSkillDirectory(at: path(home, app, name), extraFiles: files)
    }

    private func register(_ home: SkillTestHome, _ service: SkillsService, _ name: String, _ files: [String: String] = [:]) async throws -> Skill {
        let shared = try home.makeSSOTSkill(name, extraFiles: files)
        let row = Skill(
            id: .local(directory: name), name: name, directory: name, installedAt: .distantPast,
            contentHash: try SkillDirectoryHasher.hash(directory: shared)
        )
        try await service.store.upsert(row)
        return row
    }

    func testPlanGroupsAndExclusionsAndIsReadOnly() async throws {
        let home = try SkillTestHome()
        let service = SkillsService(homeDirectory: home.path)
        let managed = try await register(home, service, "managed")
        try await service.setEnabled(managed.id, app: .claude, enabled: true, method: .copy)
        try home.makeSSOTSkill("same", extraFiles: ["data": "one"])
        try copy(home, .claude, "same", ["data": "one", ".DS_Store": "ignore"])
        try copy(home, .gemini, "same", ["data": "two"])
        try copy(home, .claude, "sole")
        try copy(home, .claude, "competing", ["data": "one"])
        try copy(home, .gemini, "competing", ["data": "two"])
        try copy(home, .muse, "unsupported")
        try home.makeSkillDirectory(at: home.appDirectory(.codex).appendingPathComponent(".system/same"))
        try home.makeSymlink("broken", in: .claude, rawTarget: "../../.agents/skills/missing")
        try home.makeSymlink("outside", in: .claude, rawTarget: "../../outside/missing")
        try home.makeAbsoluteSymlink("valid", in: .claude, toSSOT: "same")
        let linked = try home.makeSkillDirectory(at: home.url.appendingPathComponent("external"))
        try fm.createSymbolicLink(at: home.ssot.appendingPathComponent("linked"), withDestinationURL: linked)
        try copy(home, .claude, "linked")

        let before = home.lstatSnapshot()
        let plan = try await service.tidyPlan()
        XCTAssertEqual(plan.identical.map(\.directoryName), ["managed", "same"])
        XCTAssertEqual(plan.differs.map(\.directoryName), ["competing", "competing", "same"])
        XCTAssertEqual(plan.onlyInApp.map(\.directoryName), ["sole"])
        XCTAssertEqual(plan.brokenLinks.map(\.directoryName), ["broken"])
        XCTAssertEqual(home.lstatSnapshot(), before)
        let preferredCopies = try await service.tidyPlan(syncMethod: .copy)
        XCTAssertEqual(preferredCopies.identical.map(\.directoryName), ["same"])
    }

    func testStrictComparisonCountsHiddenFilesAndExecuteBitsWithoutChangingOtherCopies() async throws {
        let home = try SkillTestHome()
        let service = SkillsService(homeDirectory: home.path)
        _ = try await register(home, service, "alpha", ["start": "echo hello", ".env": "shared"])
        try copy(home, .claude, "alpha", ["start": "echo hello", ".env": "copy"])
        let gemini = try copy(home, .gemini, "alpha", ["start": "echo hello", ".env": "shared"])
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gemini.appendingPathComponent("start").path)
        try copy(home, .grok, "alpha", ["start": "echo hello", ".env": "shared", ".nested/value": "private"])
        try copy(home, .cursor, "alpha", ["start": "echo hello", ".env": "shared"])
        try home.makeSkillDirectory(at: home.appDirectory(.codex).appendingPathComponent(".system/alpha"))
        let plan = try await service.tidyPlan()
        XCTAssertEqual(Set(plan.differs.map(\.app)), [.claude, .gemini, .grok])
        XCTAssertEqual(plan.identical.map(\.app), [.cursor])
        let first = await service.installedSkills()
        XCTAssertEqual(first.first?.actionableCopyCount, 3)
        XCTAssertEqual(first.first?.otherCopies.count, 5)
        XCTAssertEqual(first.first?.otherCopies.filter(\.sameAsShared).count, 4)
        let computations = await service.copyHashComputations
        _ = await service.installedSkills()
        let afterPoll = await service.copyHashComputations
        XCTAssertEqual(afterPoll, computations)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: gemini.appendingPathComponent("start").path)
        let afterModeChange = await service.installedSkills()
        XCTAssertEqual(afterModeChange.first?.actionableCopyCount, 2)
    }

    func testRegisteredClaudeCopyIsExcludedAfterReopeningRegistry() async throws {
        let home = try SkillTestHome()
        let name = "app-intents-specialist"
        let installer = SkillsService(homeDirectory: home.path)
        let row = try await register(home, installer, name, ["references/guide": "text"])
        try await installer.setEnabled(row.id, app: .claude, enabled: true, method: .copy)
        let copiedHash = try SkillDirectoryHasher.hash(directory: path(home, .claude, name))
        let reader = SkillsService(homeDirectory: home.path)
        let persisted = await reader.store.skill(with: row.id)
        XCTAssertEqual(persisted?.apps[.claude]?.contentHashAtCopy, copiedHash)
        let listed = await reader.installedSkills()
        XCTAssertEqual(listed.first?.otherCopies, [])
        XCTAssertEqual(listed.first?.actionableCopyCount, 0)
    }

    func testHiddenEditToManagedCopyCountsWithoutChangingProjectionOwnership() async throws {
        let home = try SkillTestHome()
        let service = SkillsService(homeDirectory: home.path)
        let row = try await register(home, service, "alpha")
        try await service.setEnabled(row.id, app: .claude, enabled: true, method: .copy)
        let copy = path(home, .claude, "alpha")
        try home.write("private value", to: copy.appendingPathComponent(".env"))
        let first = await service.installedSkills()
        XCTAssertEqual(first.first?.apps[.claude]?.method, .copy)
        XCTAssertEqual(first.first?.otherCopies, [])
        XCTAssertEqual(first.first?.actionableCopyCount, 1)
        let rehashes = await service.reloadRehashCount
        _ = await service.installedSkills()
        let afterPoll = await service.reloadRehashCount
        XCTAssertEqual(afterPoll, rehashes)

        let plan = try await service.tidyPlan(syncMethod: .copy)
        let item = try XCTUnwrap(plan.differs.first)
        let result = try await service.applyTidy([.init(item, choice: .keepBoth)])
        XCTAssertEqual(result.items.map(\.status), [.applied])
        let suppressed = await service.installedSkills()
        XCTAssertEqual(suppressed.first?.actionableCopyCount, 0)
        XCTAssertEqual(suppressed.first?.apps[.claude]?.method, .copy)
    }

    func testApplySkipsChangedCopiesAndReportsASeparateFailure() async throws {
        let home = try SkillTestHome()
        let service = SkillsService(homeDirectory: home.path)
        for name in ["good", "edited", "bad-choice"] {
            try home.makeSSOTSkill(name)
            try copy(home, .claude, name)
        }
        let plan = try await service.tidyPlan()
        try home.write("edited", to: path(home, .claude, "edited").appendingPathComponent(".env"))
        let result = try await service.applyTidy(plan.identical.map { item in
            .init(item, choice: item.directoryName == "bad-choice" ? .removeBrokenLink : .useShared)
        })
        XCTAssertEqual(result.items.map(\.status), [.failed(.invalidSelection), .changed, .applied])
        XCTAssertEqual(SkillFileSystem.kind(of: path(home, .claude, "good")), .symlink)
        XCTAssertEqual(home.contents(of: path(home, .claude, "edited").appendingPathComponent(".env")), "edited")
    }

    func testUseCopyReplacesSharedAndManagedCopyAndUndoRestoresReceipts() async throws {
        let home = try SkillTestHome()
        let service = SkillsService(homeDirectory: home.path)
        let original = try await register(home, service, "alpha", ["data": "shared", ".env": "original"])
        try await service.setEnabled(original.id, app: .gemini, enabled: true, method: .copy)
        let before = await service.store.skill(with: original.id)
        let independent = try copy(home, .claude, "alpha", ["data": "copy", ".env": "candidate"])
        let originalInode = try fm.attributesOfItem(atPath: independent.path)[.systemFileNumber] as? NSNumber
        let plan = try await service.tidyPlan()
        let item = try XCTUnwrap(plan.differs.first)
        let result = try await service.applyTidy([.init(item, choice: .useCopy)])
        XCTAssertEqual(result.items.map(\.status), [.applied])
        XCTAssertEqual(home.contents(of: home.ssot.appendingPathComponent("alpha/.env")), "candidate")
        XCTAssertEqual(home.contents(of: path(home, .gemini, "alpha").appendingPathComponent("data")), "copy")
        XCTAssertEqual(SkillFileSystem.kind(of: independent), .symlink)
        let journal = SkillTidyJournal(homeDirectory: home.path)
        let entry = try XCTUnwrap(journal.load(result.batchID).entries.first)
        let index = try XCTUnwrap(entry.steps.firstIndex { $0.app == .claude })
        let payload = journal.payload(result.batchID, entry: entry, index: index)
        XCTAssertEqual(try fm.attributesOfItem(atPath: payload.path)[.systemFileNumber] as? NSNumber, originalInode)

        let fresh = SkillsService(homeDirectory: home.path)
        let undone = try await fresh.undoTidy(result.batchID)
        XCTAssertEqual(undone.items.map(\.status), [.undone])
        XCTAssertEqual(home.contents(of: home.ssot.appendingPathComponent("alpha/.env")), "original")
        XCTAssertEqual(home.contents(of: independent.appendingPathComponent(".env")), "candidate")
        XCTAssertEqual(home.contents(of: path(home, .gemini, "alpha").appendingPathComponent("data")), "shared")
        let restored = await fresh.store.skill(with: original.id)
        XCTAssertEqual(restored, before)
        let repeated = try await fresh.undoTidy(result.batchID)
        XCTAssertEqual(repeated.items.map(\.status), [.undone])
    }

    func testPromotesMatchingPeersAndResolvesUnsharedConflictWithExplicitWinner() async throws {
        let home = try SkillTestHome()
        let service = SkillsService(homeDirectory: home.path)
        for app in [SkillAppTarget.claude, .gemini] { try copy(home, app, "sole") }
        try copy(home, .claude, "conflict", ["data": "winner"])
        try copy(home, .gemini, "conflict", ["data": "other"])
        let plan = try await service.tidyPlan()
        let selections = plan.onlyInApp.map { SkillTidySelection($0, choice: .useCopy) }
            + plan.differs.reversed().map { SkillTidySelection($0, choice: $0.app == .claude ? .useCopy : .useShared) }
        let result = try await service.applyTidy(selections)
        XCTAssertEqual(result.items.map(\.status), [.applied, .applied, .applied, .applied])
        XCTAssertEqual(home.contents(of: home.ssot.appendingPathComponent("conflict/data")), "winner")
        let undone = try await service.undoTidy(result.batchID)
        XCTAssertEqual(undone.items.map(\.status), [.undone, .undone, .undone, .undone])
        XCTAssertFalse(home.exists(home.ssot.appendingPathComponent("sole")))
        XCTAssertFalse(home.exists(home.ssot.appendingPathComponent("conflict")))
        XCTAssertEqual(home.contents(of: path(home, .gemini, "conflict").appendingPathComponent("data")), "other")
        let rows = await service.store.all()
        XCTAssertTrue(rows.isEmpty)
    }

    func testUndoSkipsChangedTargetAndSharedContentAndRestoresOtherItems() async throws {
        let home = try SkillTestHome()
        let service = SkillsService(homeDirectory: home.path)
        for name in ["target-edited", "shared-edited", "safe"] {
            _ = try await register(home, service, name)
            try copy(home, .claude, name)
        }
        let plan = try await service.tidyPlan()
        let applied = try await service.applyTidy(plan.identical.map { .init($0, choice: .useShared) })
        XCTAssertEqual(applied.items.map(\.status), [.applied, .applied, .applied])
        let targetEdited = path(home, .claude, "target-edited")
        try fm.removeItem(at: targetEdited)
        try home.makeAbsoluteSymlink("target-edited", in: .claude, toSSOT: "safe")
        try home.write("later", to: home.ssot.appendingPathComponent("shared-edited/.env"))
        let result = try await service.undoTidy(applied.batchID)
        let status = Dictionary(uniqueKeysWithValues: result.items.map { ($0.id.directoryName, $0.status) })
        XCTAssertEqual(status["target-edited"], .changed)
        XCTAssertEqual(status["shared-edited"], .changed)
        XCTAssertEqual(status["safe"], .undone)
        XCTAssertEqual(SkillFileSystem.kind(of: targetEdited), .symlink)
        XCTAssertEqual(SkillFileSystem.kind(of: path(home, .claude, "safe")), .directory)
    }

    func testInterruptedRenameRecoversOriginalAndExistingReceiptAfterRestart() async throws {
        let home = try SkillTestHome()
        let service = SkillsService(homeDirectory: home.path)
        let row = try await register(home, service, "alpha")
        try await service.setEnabled(row.id, app: .claude, enabled: true, method: .copy)
        let before = await service.store.skill(with: row.id)
        var after = before
        after?.apps[.claude] = .init(method: .symlink)
        let source = path(home, .claude, "alpha")
        let shared = home.ssot.appendingPathComponent("alpha")
        let state = try SkillTidyPathState.inspect(source)
        let journal = SkillTidyJournal(homeDirectory: home.path)
        let id = UUID()
        try journal.create(id: id)
        var manifest = try journal.load(id)
        let itemID = SkillTidyItem.ID(app: .claude, directoryName: "alpha")
        let entry = SkillTidyJournal.Entry(
            token: UUID(), id: itemID, phase: .prepared,
            steps: [.init(app: .claude, before: state, after: .link(shared.path))],
            sharedGuard: try .inspect(shared), beforeSkill: before, afterSkill: after, suppression: nil
        )
        manifest.entries.append(entry)
        try journal.save(manifest)
        try journal.evacuate(source, to: journal.payload(id, entry: entry, index: 0), expected: state)
        XCTAssertFalse(home.exists(source))
        let reopened = SkillsService(homeDirectory: home.path)
        XCTAssertEqual(reopened.tidyBatches().first?.interrupted, true)
        let polled = await reopened.installedSkills()
        XCTAssertEqual(polled.first?.apps, before?.apps)
        let undone = try await reopened.undoTidy(id)
        XCTAssertEqual(undone.items.map(\.status), [.undone])
        XCTAssertEqual(try SkillTidyPathState.inspect(source), state)
        let restored = await reopened.store.skill(with: row.id)
        XCTAssertEqual(restored?.apps, before?.apps)
    }

    func testBrokenLinkRemovalAndUndoPreserveRelativeTarget() async throws {
        let home = try SkillTestHome()
        let service = SkillsService(homeDirectory: home.path)
        let target = "../../.agents/skills/missing"
        try home.makeSymlink("dangling", in: .claude, rawTarget: target)
        let plan = try await service.tidyPlan()
        let broken = try XCTUnwrap(plan.brokenLinks.first)
        let result = try await service.applyTidy([.init(broken, choice: .removeBrokenLink)])
        XCTAssertEqual(result.items.map(\.status), [.applied])
        let url = path(home, .claude, "dangling")
        XCTAssertFalse(home.exists(url))
        let undo = try await service.undoTidy(result.batchID)
        XCTAssertEqual(undo.items.map(\.status), [.undone])
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: url.path), target)
    }

    func testRejectsSymlinkAncestorAndAReplacedSource() async throws {
        let home = try SkillTestHome()
        let service = SkillsService(homeDirectory: home.path)
        try home.makeSSOTSkill("alpha")
        try home.makeSSOTSkill("beta")
        try copy(home, .claude, "alpha")
        let beta = try copy(home, .gemini, "beta")
        let original = try await service.tidyPlan()
        let redirected = try home.makeDirectory(home.url.appendingPathComponent("redirected"))
        try fm.moveItem(at: home.appDirectory(.claude), to: redirected.appendingPathComponent("skills"))
        try fm.createSymbolicLink(at: home.appDirectory(.claude), withDestinationURL: redirected.appendingPathComponent("skills"))
        try fm.removeItem(at: beta)
        try fm.createSymbolicLink(at: beta, withDestinationURL: home.ssot.appendingPathComponent("beta"))
        let plannedAgain = try await service.tidyPlan()
        XCTAssertTrue(plannedAgain.identical.isEmpty)
        let result = try await service.applyTidy(original.identical.map { .init($0, choice: .useShared) })
        XCTAssertEqual(result.items.map(\.status), [.changed, .changed])
        XCTAssertEqual(SkillFileSystem.kind(of: redirected.appendingPathComponent("skills/alpha")), .directory)
        XCTAssertEqual(SkillFileSystem.kind(of: beta), .symlink)
    }

    func testTidyRetentionIsIndependentOfExistingBackups() async throws {
        let home = try SkillTestHome()
        let service = SkillsService(homeDirectory: home.path)
        let row = try await register(home, service, "alpha")
        let manager = SkillBackupManager(homeDirectory: home.path)
        let legacy = try manager.createBackup(of: "alpha", skill: row)
        var ids: [UUID] = []
        for index in 0..<6 {
            let name = "skill-\(index)"
            try home.makeSSOTSkill(name)
            try copy(home, .claude, name)
            let plan = try await service.tidyPlan()
            let item = try XCTUnwrap(plan.identical.first)
            let result = try await service.applyTidy([.init(item, choice: .useShared)])
            XCTAssertEqual(result.items.map(\.status), [.applied])
            ids.append(result.batchID)
        }
        XCTAssertEqual(manager.listBackups().map { $0.url.path }, [legacy.path])
        XCTAssertEqual(Set(service.tidyBatches().map(\.id)), Set(ids.dropFirst()))
        let journal = SkillTidyJournal(homeDirectory: home.path)
        XCTAssertThrowsError(try manager.deleteBackup(journal.batch(ids[1])))
        manager.prune(keeping: 0)
        XCTAssertTrue(manager.listBackups().isEmpty)
        XCTAssertEqual(service.tidyBatches().count, 5)
    }

    func testKeepBothPersistsAndAnEditToEitherSideReopensIt() async throws {
        let home = try SkillTestHome()
        let service = SkillsService(homeDirectory: home.path)
        _ = try await register(home, service, "alpha", ["data": "shared"])
        let source = try copy(home, .claude, "alpha", ["data": "copy"])
        let plan = try await service.tidyPlan()
        let item = try XCTUnwrap(plan.differs.first)
        let batch = try await service.applyTidy([.init(item, choice: .keepBoth)])
        XCTAssertEqual(batch.items.map(\.status), [.applied])
        let reopened = SkillsService(homeDirectory: home.path)
        let suppressed = await reopened.installedSkills()
        XCTAssertEqual(suppressed.first?.actionableCopyCount, 0)
        XCTAssertEqual(suppressed.first?.otherCopies.count, 1)
        let suppressedPlan = try await reopened.tidyPlan()
        XCTAssertTrue(suppressedPlan.differs.isEmpty)
        try home.write("new", to: source.appendingPathComponent(".env"))
        let newCopy = await reopened.installedSkills()
        XCTAssertEqual(newCopy.first?.actionableCopyCount, 1)
        try fm.removeItem(at: source.appendingPathComponent(".env"))
        try home.write("new", to: home.ssot.appendingPathComponent("alpha/.env"))
        let newShared = await reopened.installedSkills()
        XCTAssertEqual(newShared.first?.actionableCopyCount, 1)
        try fm.removeItem(at: home.ssot.appendingPathComponent("alpha/.env"))
        let undone = try await reopened.undoTidy(batch.batchID)
        XCTAssertEqual(undone.items.map(\.status), [.undone])
        let unsuppressed = try await reopened.tidyPlan()
        XCTAssertEqual(unsuppressed.differs.count, 1)
    }

    func testUndoRetainsAnUnrelatedProjectionWrittenToTheRegistryLater() async throws {
        let home = try SkillTestHome()
        let service = SkillsService(homeDirectory: home.path)
        let row = try await register(home, service, "alpha")
        try copy(home, .claude, "alpha")
        let plan = try await service.tidyPlan()
        let item = try XCTUnwrap(plan.identical.first)
        let batch = try await service.applyTidy([.init(item, choice: .useShared)])
        XCTAssertEqual(batch.items.map(\.status), [.applied])

        let anotherService = SkillsService(homeDirectory: home.path)
        try await anotherService.setEnabled(row.id, app: .grok, enabled: true, method: .symlink)
        let undone = try await service.undoTidy(batch.batchID)
        XCTAssertEqual(undone.items.map(\.status), [.undone])
        let current = await service.store.skill(with: row.id)
        XCTAssertEqual(current?.apps.keys.sorted(by: { $0.rawValue < $1.rawValue }), [.grok])
        XCTAssertEqual(SkillFileSystem.kind(of: path(home, .grok, "alpha")), .symlink)
    }

    func testKeepBothFallsBackToLastGoodAndRefusesToOverwriteUnknownState() async throws {
        let home = try SkillTestHome()
        let service = SkillsService(homeDirectory: home.path)
        for name in ["alpha", "beta", "gamma"] {
            _ = try await register(home, service, name, ["data": "shared"])
            try copy(home, .claude, name, ["data": "copy"])
        }
        let plan = try await service.tidyPlan()
        let result = try await service.applyTidy(plan.differs.prefix(2).map { .init($0, choice: .keepBoth) })
        XCTAssertEqual(result.items.map(\.status), [.applied, .applied])
        let state = SkillTidyDecisions(homeDirectory: home.path)
        try home.write("corrupt primary", to: state.url)
        var before = home.lstatSnapshot()
        let recovered = try await service.tidyPlan()
        XCTAssertEqual(recovered.differs.map(\.directoryName), ["beta", "gamma"])
        XCTAssertEqual(home.lstatSnapshot(), before, "Planning must not quarantine the unreadable file")

        let backup = LastGoodStateFile(url: state.url, maxBytes: 4096).backupURL
        try home.write("corrupt backup", to: backup)
        before = home.lstatSnapshot()
        let unknown = try await service.tidyPlan()
        XCTAssertEqual(unknown.differs.count, 3)
        XCTAssertEqual(home.lstatSnapshot(), before)
        let gamma = try XCTUnwrap(unknown.differs.last)
        let failed = try await service.applyTidy([.init(gamma, choice: .keepBoth)])
        XCTAssertEqual(failed.items.map(\.status), [.failed(.unavailable)])
        XCTAssertEqual(home.contents(of: state.url), "corrupt primary")
        XCTAssertEqual(home.contents(of: backup), "corrupt backup")
    }

    func testEmptyAttemptDoesNotConsumeAnUndoSlot() async throws {
        let home = try SkillTestHome()
        let service = SkillsService(homeDirectory: home.path)
        try home.makeSSOTSkill("alpha")
        try copy(home, .claude, "alpha")
        let plan = try await service.tidyPlan()
        let selection = SkillTidySelection(try XCTUnwrap(plan.identical.first), choice: .useShared)
        let applied = try await service.applyTidy([selection])
        for _ in 0..<5 {
            let stale = try await service.applyTidy([selection])
            XCTAssertEqual(stale.items.map(\.status), [.changed])
        }
        XCTAssertEqual(service.tidyBatches().map(\.id), [applied.batchID])
    }

    /// `/private/var/…` and `/var/…` are one directory, and Foundation drops
    /// the prefix only from paths that exist. A missing file under such a home
    /// used to walk to `/` and loop there forever.
    func testAncestorChecksEndUnderAPrivatePrefixedHome() throws {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("tidy-private-\(UUID().uuidString)")
        let spelled = base.path.hasPrefix("/private") ? base.path : "/private" + base.path
        try FileManager.default.createDirectory(atPath: spelled + "/.vibebar", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: spelled) }
        for home in [spelled, String(spelled.dropFirst("/private".count))] {
            XCTAssertNoThrow(try SkillFileSystem.validateExistingDirectoryAncestors(
                URL(fileURLWithPath: spelled + "/.vibebar/missing.json"), homeDirectory: home
            ))
            // Missing parents keep the other spelling, so this may be refused.
            // What matters is that it returns.
            try? SkillFileSystem.validateExistingDirectoryAncestors(
                URL(fileURLWithPath: spelled + "/.vibebar/absent/deeper/missing.json"), homeDirectory: home
            )
            XCTAssertThrowsError(try SkillFileSystem.validateDirectoryAncestors(
                URL(fileURLWithPath: spelled + "/.vibebar/absent/missing.json"), homeDirectory: home
            ))
            XCTAssertThrowsError(try SkillFileSystem.validateExistingDirectoryAncestors(
                URL(fileURLWithPath: "/private/outside/missing.json"), homeDirectory: home
            ))
        }
    }

    func testCancelledPlanThrows() async throws {
        let home = try SkillTestHome()
        let service = SkillsService(homeDirectory: home.path)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await service.tidyPlan()
        }
        do {
            _ = try await task.value
            XCTFail("Cancelled plan succeeded")
        } catch is CancellationError {
            // Cancellation propagates through the detached scan.
        }
    }
}
