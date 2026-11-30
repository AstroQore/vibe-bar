import XCTest
@testable import VibeBarCore

final class SkillsServiceTests: XCTestCase {
    func testInstallLocalCopiesIntoTheSSOTAndEnablesNothing() async throws {
        let home = try SkillTestHome()
        let staging = try home.makeSkillDirectory(
            at: home.url.appendingPathComponent("Downloads/alpha"),
            name: "alpha-skill",
            description: "from disk",
            extraFiles: ["ref.md": "payload"]
        )
        let service = SkillsService(homeDirectory: home.path)

        let skill = try await service.installLocal(from: staging, name: "alpha")

        XCTAssertEqual(skill.id, .local(directory: "alpha"))
        XCTAssertEqual(skill.name, "alpha-skill")
        XCTAssertEqual(skill.description, "from disk")
        XCTAssertTrue(skill.apps.isEmpty)
        XCTAssertEqual(
            home.contents(of: home.ssot.appendingPathComponent("alpha/ref.md")),
            "payload"
        )
        XCTAssertEqual(
            skill.contentHash,
            try SkillDirectoryHasher.hash(directory: home.ssot.appendingPathComponent("alpha"))
        )
        let installed = await service.installedSkills()
        XCTAssertEqual(installed.map(\.directory), ["alpha"])
        for app in SkillAppTarget.allCases {
            XCTAssertFalse(home.exists(home.appDirectory(app)))
        }
    }

    func testInstallLocalRefusesAnExistingDirectoryAndANonSkill() async throws {
        let home = try SkillTestHome()
        let staging = try home.makeSkillDirectory(at: home.url.appendingPathComponent("Downloads/alpha"))
        let service = SkillsService(homeDirectory: home.path)
        _ = try await service.installLocal(from: staging, name: "alpha")

        do {
            _ = try await service.installLocal(from: staging, name: "alpha")
            XCTFail("expected a conflict")
        } catch {
            XCTAssertEqual(error as? SkillError, .directoryConflict("alpha"))
        }

        let bare = try home.makeDirectory(home.url.appendingPathComponent("Downloads/bare"))
        do {
            _ = try await service.installLocal(from: bare, name: "bare")
            XCTFail("expected a missing SKILL.md")
        } catch {
            XCTAssertEqual(error as? SkillError, .missingSkillMD("bare"))
        }
        XCTAssertFalse(home.exists(home.ssot.appendingPathComponent("bare")))
    }

    func testSetEnabledMaterializesThenPersists() async throws {
        let home = try SkillTestHome()
        let staging = try home.makeSkillDirectory(at: home.url.appendingPathComponent("Downloads/alpha"))
        let service = SkillsService(homeDirectory: home.path)
        let skill = try await service.installLocal(from: staging, name: "alpha")

        let enabled = try await service.setEnabled(skill.id, app: .claude, enabled: true)
        XCTAssertTrue(enabled)
        XCTAssertEqual(
            SkillFileSystem.kind(of: home.appDirectory(.claude).appendingPathComponent("alpha")),
            .symlink
        )
        let afterEnable = await service.skill(with: skill.id)
        XCTAssertEqual(afterEnable?.apps[.claude]?.method, .symlink)
        let persisted = await SkillsStore(homeDirectory: home.path).all()
        XCTAssertEqual(persisted.first?.projectedApps, [.claude])

        let disabled = try await service.setEnabled(skill.id, app: .claude, enabled: false)
        XCTAssertTrue(disabled)
        XCTAssertFalse(home.exists(home.appDirectory(.claude).appendingPathComponent("alpha")))
        let afterDisable = await SkillsStore(homeDirectory: home.path).all()
        XCTAssertEqual(afterDisable.first?.projectedApps, [])
    }

    func testInstalledSkillsClearsARecordedSymlinkRemovedOutsideVibeBar() async throws {
        let home = try SkillTestHome()
        let staging = try home.makeSkillDirectory(at: home.url.appendingPathComponent("Downloads/alpha"))
        let service = SkillsService(homeDirectory: home.path)
        let skill = try await service.installLocal(from: staging, name: "alpha")
        _ = try await service.setEnabled(skill.id, app: .claude, enabled: true, method: .symlink)

        let destination = home.appDirectory(.claude).appendingPathComponent("alpha")
        try FileManager.default.removeItem(at: destination)

        let live = await service.installedSkills()
        XCTAssertFalse(try XCTUnwrap(live.first).isEnabled(for: .claude))
        let persisted = await SkillsStore(homeDirectory: home.path).all()
        XCTAssertFalse(try XCTUnwrap(persisted.first).isEnabled(for: .claude))
    }

    func testInstalledSkillsRejectsARecordedLinkReplacedByAForeignDirectory() async throws {
        let home = try SkillTestHome()
        let staging = try home.makeSkillDirectory(at: home.url.appendingPathComponent("Downloads/alpha"))
        let service = SkillsService(homeDirectory: home.path)
        let skill = try await service.installLocal(from: staging, name: "alpha")
        _ = try await service.setEnabled(skill.id, app: .claude, enabled: true, method: .symlink)

        let destination = home.appDirectory(.claude).appendingPathComponent("alpha")
        try FileManager.default.removeItem(at: destination)
        try home.makeSkillDirectory(at: destination, extraFiles: ["owner.txt": "user"])

        let live = await service.installedSkills()
        XCTAssertFalse(try XCTUnwrap(live.first).isEnabled(for: .claude))
        XCTAssertEqual(home.contents(of: destination.appendingPathComponent("owner.txt")), "user")
    }

    func testStoreRevisionRejectsConcurrentAndSameValueABAReconciliation() async throws {
        let home = try SkillTestHome()
        let store = SkillsStore(homeDirectory: home.path)
        let original = SkillMaterialization(method: .symlink)
        let replacement = SkillMaterialization(method: .copy, contentHashAtCopy: "new")
        let cursor = SkillMaterialization(method: .symlink)
        let snapshot = Skill(
            id: .local(directory: "alpha"),
            name: "Alpha",
            directory: "alpha",
            installedAt: Date(timeIntervalSince1970: 1),
            apps: [.claude: original]
        )
        var reconciled = snapshot
        reconciled.apps[.claude] = nil
        var current = snapshot
        current.apps[.cursor] = cursor
        try await store.upsert(snapshot)
        let stale = await store.snapshot()
        // Same-value write: semantically a reinstall even though the mapping
        // compares equal to the old snapshot.
        try await store.upsert(snapshot)
        let afterABA = try await store.applyReconciliation(
            expectedRevision: stale.revision,
            appsBySkill: [snapshot.id: reconciled.apps]
        )
        XCTAssertEqual(afterABA.first?.apps[.claude], original)

        let fresh = await store.snapshot()
        try await store.upsert(current)
        let afterConcurrent = try await store.applyReconciliation(
            expectedRevision: fresh.revision,
            appsBySkill: [snapshot.id: reconciled.apps]
        )
        XCTAssertEqual(afterConcurrent.first?.apps[.claude], original)
        XCTAssertEqual(afterConcurrent.first?.apps[.cursor], cursor)

        current.apps[.claude] = replacement
        try await store.upsert(current)
        let changed = await store.snapshot()
        var removeClaude = current.apps
        removeClaude[.claude] = nil
        let applied = try await store.applyReconciliation(
            expectedRevision: changed.revision,
            appsBySkill: [snapshot.id: removeClaude]
        )
        XCTAssertNil(applied.first?.apps[.claude])
        XCTAssertEqual(applied.first?.apps[.cursor], cursor)
    }

    func testFailedMaterializeLeavesTheStoreUntouched() async throws {
        let home = try SkillTestHome()
        let staging = try home.makeSkillDirectory(at: home.url.appendingPathComponent("Downloads/alpha"))
        let service = SkillsService(homeDirectory: home.path)
        let skill = try await service.installLocal(from: staging, name: "alpha")

        // The engine refuses a source without SKILL.md; because the file
        // operation runs first, the enable bit must not be recorded.
        try FileManager.default.removeItem(at: home.ssot.appendingPathComponent("alpha/SKILL.md"))
        do {
            _ = try await service.setEnabled(skill.id, app: .claude, enabled: true)
            XCTFail("expected the materialize to fail")
        } catch {
            XCTAssertEqual(error as? SkillError, .missingSkillMD("alpha"))
        }

        let inMemory = await service.skill(with: skill.id)
        XCTAssertEqual(inMemory?.apps, [:])
        let onDisk = await SkillsStore(homeDirectory: home.path).all()
        XCTAssertEqual(onDisk.first?.apps, [:])
        XCTAssertFalse(home.exists(home.appDirectory(.claude).appendingPathComponent("alpha")))
    }

    func testDisableClearsTheBitButKeepsAModifiedCopy() async throws {
        let home = try SkillTestHome()
        let staging = try home.makeSkillDirectory(
            at: home.url.appendingPathComponent("Downloads/alpha"),
            extraFiles: ["ref.md": "payload"]
        )
        let service = SkillsService(homeDirectory: home.path)
        let skill = try await service.installLocal(from: staging, name: "alpha")
        _ = try await service.setEnabled(skill.id, app: .grok, enabled: true, method: .copy)

        let destination = home.appDirectory(.grok).appendingPathComponent("alpha")
        try home.write("edited by the user", to: destination.appendingPathComponent("ref.md"))

        let removed = try await service.setEnabled(skill.id, app: .grok, enabled: false)
        XCTAssertFalse(removed)
        XCTAssertEqual(SkillFileSystem.kind(of: destination), .directory)
        XCTAssertEqual(home.contents(of: destination.appendingPathComponent("ref.md")), "edited by the user")
        let stored = await service.skill(with: skill.id)
        XCTAssertEqual(stored?.projectedApps, [])
    }

    func testEnableIsAnHonestNoOpForASharedRootHarnessWithoutANativeSwitch() async throws {
        let home = try SkillTestHome()
        let staging = try home.makeSkillDirectory(at: home.url.appendingPathComponent("staging/pdf"))
        let service = SkillsService(homeDirectory: home.path)
        let skill = try await service.installLocal(from: staging, name: "pdf")

        // Cursor scans the SSOT itself and has no per-skill config, so there
        // is no layer for `.enable` to change — the call must say so instead
        // of reporting success.
        let changed = try await service.setActivation(skill.id, app: .cursor, action: .enable)

        XCTAssertFalse(changed)
        XCTAssertFalse(home.exists(home.appDirectory(.cursor).appendingPathComponent("pdf")))
        let installed = await service.installedSkills()
        let live = try XCTUnwrap(installed.first)
        XCTAssertEqual(live.activationState(for: .cursor), .coupled)
        XCTAssertNil(live.apps[.cursor])
    }

    func testSetEnabledRejectsAnUnknownSkill() async throws {
        let home = try SkillTestHome()
        let service = SkillsService(homeDirectory: home.path)
        do {
            _ = try await service.setEnabled(.local(directory: "ghost"), app: .claude, enabled: true)
            XCTFail("expected notInstalled")
        } catch {
            XCTAssertEqual(error as? SkillError, .notInstalled(.local(directory: "ghost")))
        }
    }

    func testUninstallBacksUpThenRemovesEverywhere() async throws {
        let home = try SkillTestHome()
        let staging = try home.makeSkillDirectory(
            at: home.url.appendingPathComponent("Downloads/alpha"),
            extraFiles: ["ref.md": "payload"]
        )
        let service = SkillsService(homeDirectory: home.path)
        let skill = try await service.installLocal(from: staging, name: "alpha")
        _ = try await service.setEnabled(skill.id, app: .claude, enabled: true, method: .symlink)
        _ = try await service.setEnabled(skill.id, app: .grok, enabled: true, method: .copy)

        let result = try await service.uninstall(skill.id)

        XCTAssertEqual(result.removedByApp[.claude], true)
        XCTAssertEqual(result.removedByApp[.grok], true)
        XCTAssertFalse(home.exists(home.appDirectory(.claude).appendingPathComponent("alpha")))
        XCTAssertFalse(home.exists(home.appDirectory(.grok).appendingPathComponent("alpha")))
        XCTAssertFalse(home.exists(home.ssot.appendingPathComponent("alpha")))
        let remaining = await service.installedSkills()
        XCTAssertTrue(remaining.isEmpty)

        let backupURL = try XCTUnwrap(result.backupURL)
        XCTAssertEqual(
            home.contents(of: backupURL.appendingPathComponent("skill/ref.md")),
            "payload"
        )
        XCTAssertEqual(service.listBackups().count, 1)

        let restored = try await service.restoreBackup(backupURL)
        XCTAssertEqual(restored.directory, "alpha")
        XCTAssertTrue(home.exists(home.ssot.appendingPathComponent("alpha/SKILL.md")))
        let afterRestore = await service.installedSkills()
        XCTAssertEqual(afterRestore.map(\.directory), ["alpha"])
    }

    func testUninstallLeavesAForeignDirectoryBehindAndReportsIt() async throws {
        let home = try SkillTestHome()
        let staging = try home.makeSkillDirectory(at: home.url.appendingPathComponent("Downloads/alpha"))
        let service = SkillsService(homeDirectory: home.path)
        let skill = try await service.installLocal(from: staging, name: "alpha")
        let foreign = home.appDirectory(.hermes).appendingPathComponent("alpha")
        try home.makeSkillDirectory(at: foreign, extraFiles: ["ref.md": "hand written"])

        let result = try await service.uninstall(skill.id)

        XCTAssertEqual(result.removedByApp[.hermes], false)
        XCTAssertEqual(result.retainedApps, [.hermes])
        XCTAssertEqual(home.contents(of: foreign.appendingPathComponent("ref.md")), "hand written")
        XCTAssertFalse(home.exists(home.ssot.appendingPathComponent("alpha")))
    }

    func testUninstallRemovesAManagedSkillWhoseSharedFolderIsGone() async throws {
        let home = try SkillTestHome()
        let staging = try home.makeSkillDirectory(at: home.url.appendingPathComponent("Downloads/alpha"))
        let service = SkillsService(homeDirectory: home.path)
        let skill = try await service.installLocal(from: staging, name: "alpha")
        try FileManager.default.removeItem(at: home.ssot.appendingPathComponent("alpha"))

        // The reload marks the row so the page can say what happened.
        let live = await service.installedSkills()
        XCTAssertEqual(live.map(\.sharedDirectoryMissing), [true])

        let result = try await service.uninstall(skill.id)

        XCTAssertNil(result.backupURL, "nothing was left to back up")
        XCTAssertTrue(result.retainedApps.isEmpty)
        XCTAssertTrue(service.listBackups().isEmpty)
        let remaining = await service.installedSkills()
        XCTAssertTrue(remaining.isEmpty)
        let persisted = await SkillsStore(homeDirectory: home.path).all()
        XCTAssertTrue(persisted.isEmpty)
    }

    func testUninstallOfAMissingSkillRemovesItsLeftoverLinksAndCopies() async throws {
        let home = try SkillTestHome()
        let staging = try home.makeSkillDirectory(
            at: home.url.appendingPathComponent("Downloads/alpha"),
            extraFiles: ["ref.md": "payload"]
        )
        let service = SkillsService(homeDirectory: home.path)
        let skill = try await service.installLocal(from: staging, name: "alpha")
        _ = try await service.setEnabled(skill.id, app: .claude, enabled: true, method: .symlink)
        _ = try await service.setEnabled(skill.id, app: .grok, enabled: true, method: .copy)
        let foreign = home.appDirectory(.hermes).appendingPathComponent("alpha")
        try home.makeSkillDirectory(at: foreign, extraFiles: ["ref.md": "hand written"])
        try FileManager.default.removeItem(at: home.ssot.appendingPathComponent("alpha"))
        let claudeLink = home.appDirectory(.claude).appendingPathComponent("alpha")
        let grokCopy = home.appDirectory(.grok).appendingPathComponent("alpha")
        // A reload in between drops the dangling link from the record; the
        // link itself still points into the shared root and must go anyway.
        let live = await service.installedSkills()
        XCTAssertEqual(live.first?.sharedDirectoryMissing, true)
        XCTAssertEqual(SkillFileSystem.kind(of: claudeLink), .symlink)

        let result = try await service.uninstall(skill.id)

        XCTAssertNil(result.backupURL)
        XCTAssertEqual(SkillFileSystem.kind(of: claudeLink), .missing)
        XCTAssertEqual(SkillFileSystem.kind(of: grokCopy), .missing, "Vibe Bar's unchanged copy goes with the row")
        XCTAssertEqual(home.contents(of: foreign.appendingPathComponent("ref.md")), "hand written")
        XCTAssertEqual(result.retainedApps, [.hermes])
        let remaining = await service.installedSkills()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAnUnreadableSharedFolderIsNotMissingAndUninstallRefuses() async throws {
        let home = try SkillTestHome()
        let staging = try home.makeSkillDirectory(at: home.url.appendingPathComponent("Downloads/alpha"))
        let service = SkillsService(homeDirectory: home.path)
        let skill = try await service.installLocal(from: staging, name: "alpha")
        _ = try await service.setEnabled(skill.id, app: .claude, enabled: true, method: .symlink)
        let claudeLink = home.appDirectory(.claude).appendingPathComponent("alpha")
        // A parent the user cannot search: `lstat` on the skill folder fails
        // with EACCES, which says nothing about whether it exists.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: home.ssot.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.ssot.path) }
        XCTAssertEqual(SkillFileSystem.presence(of: home.ssot.appendingPathComponent("alpha")), .unreadable(EACCES))

        let live = await service.installedSkills()
        XCTAssertEqual(live.first?.sharedDirectoryMissing, false)
        XCTAssertEqual(live.first?.sharedDirectoryUnreadable, true)

        do {
            _ = try await service.uninstall(skill.id)
            XCTFail("an unreadable folder cannot be backed up, so uninstall must refuse")
        } catch {
            XCTAssertNotNil(error as? SkillError)
        }
        XCTAssertEqual(SkillFileSystem.kind(of: claudeLink), .symlink, "no link removed")
        let persisted = await SkillsStore(homeDirectory: home.path).all()
        XCTAssertEqual(persisted.map(\.directory), ["alpha"], "the record stays")
        XCTAssertTrue(service.listBackups().isEmpty)

        // Readable again, the folder is simply there.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: home.ssot.path)
        let again = await service.installedSkills()
        XCTAssertEqual(again.first?.sharedDirectoryUnreadable, false)
        XCTAssertEqual(again.first?.sharedDirectoryMissing, false)
    }

    func testPresenceTellsAbsentFromUnreadable() throws {
        let home = try SkillTestHome()
        let file = home.url.appendingPathComponent("file.txt")
        try home.write("x", to: file)
        XCTAssertEqual(SkillFileSystem.presence(of: home.url.appendingPathComponent("nope")), .absent)
        // ENOTDIR on a parent is still "nothing there".
        XCTAssertEqual(SkillFileSystem.presence(of: file.appendingPathComponent("child")), .absent)
        XCTAssertEqual(SkillFileSystem.presence(of: file), .present(.regularFile))
        XCTAssertEqual(SkillFileSystem.presence(of: home.url), .present(.directory))
    }

    func testImportAdoptedPersistsTheScannedLayout() async throws {
        let home = try SkillTestHome()
        try home.makeSSOTSkill("alpha", name: "alpha-skill")
        try home.makeSSOTSkill("beta")
        try home.makeAbsoluteSymlink("alpha", in: .claude, toSSOT: "alpha")
        try home.makeAbsoluteSymlink("alpha", in: .cursor, toSSOT: "alpha")
        let service = SkillsService(homeDirectory: home.path)

        let report = service.scanForImport()
        let imported = try await service.importAdopted(report, apps: [.claude])

        XCTAssertEqual(imported.map(\.directory), ["alpha", "beta"])
        let persisted = await SkillsStore(homeDirectory: home.path).all()
        XCTAssertEqual(persisted.count, 2)
        // Only the requested app is recorded, and it is marked as adopted.
        XCTAssertEqual(persisted.first?.projectedApps, [.claude])
        XCTAssertEqual(persisted.first?.apps[.claude]?.adopted, true)
        // Import changed nothing on disk.
        XCTAssertEqual(
            SkillFileSystem.kind(of: home.appDirectory(.cursor).appendingPathComponent("alpha")),
            .symlink
        )

        // A second import with another app selected keeps what was known.
        _ = try await service.importAdopted(report, apps: [.cursor])
        let merged = await SkillsStore(homeDirectory: home.path).all()
        XCTAssertEqual(merged.first?.projectedApps, [.claude, .cursor])
    }

    /// The lark CLI rewrote `.skill-lock.json` from a GitHub source to a
    /// `well-known` one; the scan then reported every lark skill under a
    /// `local:` id next to the `larksuite/cli:` row already on file, and the
    /// page crashed on the twin. Provenance moves; the row does not double.
    func testImportAdoptedMigratesARowWhoseProvenanceChanged() async throws {
        let home = try SkillTestHome()
        try home.makeSSOTSkill("alpha")
        try home.makeAbsoluteSymlink("alpha", in: .claude, toSSOT: "alpha")
        let service = SkillsService(homeDirectory: home.path)
        var repoRow = Skill(
            id: .repo(owner: "acme", repo: "skills", directory: "alpha"),
            name: "alpha",
            directory: "alpha",
            installedAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        repoRow.apps[.hermes] = SkillMaterialization(method: .symlink, adopted: true)
        try await SkillsStore(homeDirectory: home.path).upsert(repoRow)

        let report = service.scanForImport()
        XCTAssertEqual(report.adopted.map(\.id), [.local(directory: "alpha")])
        _ = try await service.importAdopted(report, apps: [.claude])

        let rows = await SkillsStore(homeDirectory: home.path).all()
        XCTAssertEqual(rows.map(\.id), [.local(directory: "alpha")])
        XCTAssertEqual(Set((rows.first?.apps ?? [:]).keys), [.claude, .hermes])
        // The page load that used to trap now lists one skill.
        let listed = await service.installedSkills()
        XCTAssertEqual(listed.map(\.directory), ["alpha"])
    }

    func testAdoptUnmanagedCopiesIntoTheSSOTThenMaterializes() async throws {
        let home = try SkillTestHome()
        let foreign = try home.makeSkillDirectory(
            at: home.appDirectory(.claude).appendingPathComponent("legacy-helper"),
            name: "Legacy Helper",
            description: "hand written",
            extraFiles: ["ref.md": "payload"]
        )
        let service = SkillsService(homeDirectory: home.path)

        let report = service.scanForImport()
        XCTAssertEqual(report.unmanagedDirectories.map(\.directoryName), ["legacy-helper"])

        let adopted = try await service.adoptUnmanaged(
            directoryName: "legacy-helper",
            from: .claude,
            apps: [.claude, .codex],
            method: .symlink
        )

        XCTAssertEqual(adopted.id, .local(directory: "legacy-helper"))
        XCTAssertEqual(adopted.name, "Legacy Helper")
        XCTAssertEqual(adopted.description, "hand written")
        XCTAssertEqual(
            home.contents(of: home.ssot.appendingPathComponent("legacy-helper/ref.md")),
            "payload"
        )
        XCTAssertEqual(adopted.projectedApps, [.claude, .codex])
        XCTAssertEqual(SkillFileSystem.kind(of: foreign), .symlink)
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: foreign.path),
            home.ssot.appendingPathComponent("legacy-helper").path
        )
        XCTAssertEqual(
            SkillFileSystem.kind(of: home.appDirectory(.codex).appendingPathComponent("legacy-helper")),
            .symlink
        )
        let persisted = await SkillsStore(homeDirectory: home.path).all()
        XCTAssertEqual(persisted.map(\.directory), ["legacy-helper"])
    }

    func testAdoptUnmanagedRefusesWhenTheSSOTAlreadyHasThatName() async throws {
        let home = try SkillTestHome()
        try home.makeSSOTSkill("legacy-helper")
        try home.makeSkillDirectory(at: home.appDirectory(.claude).appendingPathComponent("legacy-helper"))
        let service = SkillsService(homeDirectory: home.path)

        do {
            _ = try await service.adoptUnmanaged(
                directoryName: "legacy-helper",
                from: .claude,
                apps: [.claude]
            )
            XCTFail("expected a conflict")
        } catch {
            XCTAssertEqual(error as? SkillError, .directoryConflict("legacy-helper"))
        }
    }
}
