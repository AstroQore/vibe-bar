import XCTest
@testable import VibeBarCore

/// The companion skills Vibe Bar ships inside the app and keeps current in
/// `~/.agents/skills/`. Every test runs against a disposable home directory
/// and a disposable "bundle"; nothing here touches the machine's `~/.agents`,
/// `~/.vibebar` or Keychain.
final class CompanionSkillTests: XCTestCase {
    private var home: SkillTestHome!
    private var bundleRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        home = try SkillTestHome()
        bundleRoot = home.url.appendingPathComponent("bundle/CompanionSkills", isDirectory: true)
        try writeBundled(version: "v1")
    }

    override func tearDown() {
        home = nil
        bundleRoot = nil
        super.tearDown()
    }

    // MARK: - Install

    func testFreshInstallWritesTheSharedCopyRecordsAReceiptAndLinksHarnessesInUse() async throws {
        // Claude Code is in use (its skills folder exists); AntiGravity is not.
        try home.makeDirectory(home.appDirectory(.claude))

        let outcomes = await service().syncCompanionSkills()

        XCTAssertEqual(outcomes, [.init(directory: "vibe-bar", action: .installed)])
        let shared = home.ssot.appendingPathComponent("vibe-bar")
        XCTAssertEqual(try skillText(at: shared), bundledText("v1"))
        let row = try await XCTUnwrapAsync(await service().skill(with: .local(directory: "vibe-bar")))
        let bundledHash = try SkillDirectoryHasher.hash(directory: bundleRoot.appendingPathComponent("vibe-bar"))
        XCTAssertEqual(row.companion?.contentHash, bundledHash)
        XCTAssertEqual(row.contentHash, bundledHash)
        XCTAssertEqual(row.upstreamEligibility, .tracked)
        XCTAssertEqual(row.apps[.claude]?.method, .symlink)
        XCTAssertNil(row.apps[.antigravity])
        XCTAssertEqual(SkillFileSystem.kind(of: home.appDirectory(.antigravity)), .missing)
        XCTAssertEqual(
            SkillFileSystem.lexicalSymlinkTarget(of: home.appDirectory(.claude).appendingPathComponent("vibe-bar"))?.path,
            shared.standardizedFileURL.path
        )
        // Native harness switches are never written.
        XCTAssertEqual(SkillFileSystem.kind(of: home.url.appendingPathComponent(".codex/config.toml")), .missing)
        XCTAssertEqual(SkillFileSystem.kind(of: home.url.appendingPathComponent(".claude/settings.json")), .missing)

        // A second launch with the same bundle changes nothing.
        let again = await service().syncCompanionSkills()
        XCTAssertEqual(again, [.init(directory: "vibe-bar", action: .upToDate)])
        XCTAssertTrue(service().listBackups().isEmpty)
    }

    func testPristineCopyIsReplacedSilentlyByANewBundledVersion() async throws {
        await service().syncCompanionSkills()
        try writeBundled(version: "v2")

        let outcomes = await service().syncCompanionSkills()

        XCTAssertEqual(outcomes, [.init(directory: "vibe-bar", action: .updated)])
        XCTAssertEqual(try skillText(at: home.ssot.appendingPathComponent("vibe-bar")), bundledText("v2"))
        let row = try await XCTUnwrapAsync(await service().skill(with: .local(directory: "vibe-bar")))
        XCTAssertEqual(
            row.companion?.contentHash,
            try SkillDirectoryHasher.hash(directory: bundleRoot.appendingPathComponent("vibe-bar"))
        )
        XCTAssertTrue(service().listBackups().isEmpty, "a pristine copy is reproducible and needs no backup")
    }

    func testLocallyEditedCopyIsPreservedAndReportedAsAnUpdate() async throws {
        await service().syncCompanionSkills()
        let skillFile = home.ssot.appendingPathComponent("vibe-bar/SKILL.md")
        let edited = bundledText("v1") + "\nMy own note.\n"
        try edited.write(to: skillFile, atomically: true, encoding: .utf8)
        try writeBundled(version: "v2")

        let service = service()
        let outcomes = await service.syncCompanionSkills()

        XCTAssertEqual(outcomes, [.init(directory: "vibe-bar", action: .locallyModified)])
        XCTAssertEqual(try String(contentsOf: skillFile, encoding: .utf8), edited)
        let states = await service.lastUpdateCheck().states
        XCTAssertEqual(states.first { $0.id == .local(directory: "vibe-bar") }?.status, .locallyModifiedWithUpdate)

        // Accepting the edit does not make it Vibe Bar's to overwrite.
        try await service.acceptLocalChanges(.local(directory: "vibe-bar"))
        let afterAccept = await service.syncCompanionSkills()
        XCTAssertEqual(afterAccept, [.init(directory: "vibe-bar", action: .locallyModified)])
        XCTAssertEqual(try String(contentsOf: skillFile, encoding: .utf8), edited)

        // The Skills page's update refuses, then "Update Anyway" backs up.
        do {
            try await service.update(.local(directory: "vibe-bar"))
            XCTFail("an edited companion copy must not be replaced without confirmation")
        } catch SkillError.localChangesWouldBeOverwritten {}
        XCTAssertTrue(service.listBackups().isEmpty)

        try await service.update(.local(directory: "vibe-bar"), overwritingLocalChanges: true)
        XCTAssertEqual(try String(contentsOf: skillFile, encoding: .utf8), bundledText("v2"))
        let backups = service.listBackups()
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(
            try String(contentsOf: backups[0].url.appendingPathComponent("skill/SKILL.md"), encoding: .utf8),
            edited
        )
        let settled = await service.lastUpdateCheck().states
        XCTAssertEqual(settled.first { $0.id == .local(directory: "vibe-bar") }?.status, .upToDate)
    }

    // MARK: - Migration

    func testForeignSameNameFolderIsBackedUpAndMigratedOnce() async throws {
        // A hand-installed copy from an older setup guide: the shared folder
        // and a real copy in Claude Code's folder, neither recorded.
        try home.makeSSOTSkill("vibe-bar", name: "vibe-bar", extraFiles: ["old.md": "stale"])
        try home.makeSkillDirectory(at: home.appDirectory(.claude).appendingPathComponent("vibe-bar"), name: "vibe-bar")

        let outcomes = await service().syncCompanionSkills()

        XCTAssertEqual(outcomes, [.init(directory: "vibe-bar", action: .migrated)])
        let shared = home.ssot.appendingPathComponent("vibe-bar")
        XCTAssertEqual(try skillText(at: shared), bundledText("v1"))
        XCTAssertEqual(SkillFileSystem.kind(of: shared.appendingPathComponent("old.md")), .missing)
        let backups = service().listBackups()
        XCTAssertEqual(backups.count, 2, "the shared copy and Claude Code's copy are both backed up")
        XCTAssertTrue(backups.contains {
            (try? String(contentsOf: $0.url.appendingPathComponent("skill/old.md"), encoding: .utf8)) == "stale"
        })
        let claudeEntry = home.appDirectory(.claude).appendingPathComponent("vibe-bar")
        XCTAssertEqual(SkillFileSystem.kind(of: claudeEntry), .symlink)
        let row = try await XCTUnwrapAsync(await service().skill(with: .local(directory: "vibe-bar")))
        XCTAssertNotNil(row.companion)
        XCTAssertEqual(row.apps[.claude]?.method, .symlink)

        // One time only: the next launch has a receipt and writes nothing.
        let again = await service().syncCompanionSkills()
        XCTAssertEqual(again, [.init(directory: "vibe-bar", action: .upToDate)])
        XCTAssertEqual(service().listBackups().count, 2)
    }

    func testAdoptedRowWithoutReceiptIsBackedUpAndMigrated() async throws {
        try home.makeSSOTSkill("vibe-bar", name: "vibe-bar", extraFiles: ["old.md": "stale"])
        try home.makeAbsoluteSymlink("vibe-bar", in: .claude, toSSOT: "vibe-bar")
        let adopting = service()
        _ = try await adopting.importAdopted(adopting.scanForImport(), apps: [.claude])
        let adopted = try await XCTUnwrapAsync(await adopting.skill(with: .local(directory: "vibe-bar")))
        XCTAssertNil(adopted.companion)

        let outcomes = await service().syncCompanionSkills()

        XCTAssertEqual(outcomes, [.init(directory: "vibe-bar", action: .migrated)])
        XCTAssertEqual(try skillText(at: home.ssot.appendingPathComponent("vibe-bar")), bundledText("v1"))
        XCTAssertEqual(service().listBackups().count, 1)
        let row = try await XCTUnwrapAsync(await service().skill(with: .local(directory: "vibe-bar")))
        XCTAssertNotNil(row.companion)
        XCTAssertEqual(row.apps[.claude]?.method, .symlink, "existing projections are kept")
    }

    func testADifferentSkillUnderTheSameNameIsLeftAlone() async throws {
        try home.makeSSOTSkill("vibe-bar", name: "someone-elses-skill")
        let before = try skillText(at: home.ssot.appendingPathComponent("vibe-bar"))

        let outcomes = await service().syncCompanionSkills()

        XCTAssertEqual(outcomes, [.init(directory: "vibe-bar", action: .leftAlone)])
        XCTAssertEqual(try skillText(at: home.ssot.appendingPathComponent("vibe-bar")), before)
        let row = await service().skill(with: .local(directory: "vibe-bar"))
        XCTAssertNil(row)
        XCTAssertTrue(service().listBackups().isEmpty)
    }

    func testSymlinkedSharedFolderPointingOutsideTheRootsIsRefused() async throws {
        let outside = try home.makeSkillDirectory(
            at: home.url.appendingPathComponent("checkouts/vibe-bar", isDirectory: true),
            name: "vibe-bar"
        )
        let before = try skillText(at: outside)
        try home.makeDirectory(home.ssot)
        try FileManager.default.createSymbolicLink(
            at: home.ssot.appendingPathComponent("vibe-bar"),
            withDestinationURL: outside
        )

        let outcomes = await service().syncCompanionSkills()

        XCTAssertEqual(outcomes, [.init(directory: "vibe-bar", action: .leftAlone)])
        XCTAssertEqual(SkillFileSystem.kind(of: home.ssot.appendingPathComponent("vibe-bar")), .symlink)
        XCTAssertEqual(try skillText(at: outside), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outside.path).sorted(), ["SKILL.md"])

        // Also once Vibe Bar owned it: a receipt never licenses writing
        // through a link that replaced the folder.
        try FileManager.default.removeItem(at: home.ssot.appendingPathComponent("vibe-bar"))
        await service().syncCompanionSkills()
        try FileManager.default.removeItem(at: home.ssot.appendingPathComponent("vibe-bar"))
        try FileManager.default.createSymbolicLink(
            at: home.ssot.appendingPathComponent("vibe-bar"),
            withDestinationURL: outside
        )
        try writeBundled(version: "v2")
        let afterReceipt = await service().syncCompanionSkills()
        XCTAssertEqual(afterReceipt, [.init(directory: "vibe-bar", action: .leftAlone)])
        XCTAssertEqual(try skillText(at: outside), before)
    }

    func testAgentsFolderLinkedOutsideTheHomeIsNeverWrittenThrough() async throws {
        // `~/.agents` kept elsewhere (a dotfiles checkout), holding a
        // same-name skill that would otherwise be migrated.
        let outsideRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarCompanionOutside-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: outsideRoot) }
        let outsideSkill = try home.makeSkillDirectory(
            at: outsideRoot.appendingPathComponent("skills/vibe-bar", isDirectory: true),
            name: "vibe-bar",
            extraFiles: ["mine.md": "keep me"]
        )
        let before = try SkillDirectoryHasher.hash(directory: outsideSkill)
        try FileManager.default.createSymbolicLink(
            at: home.url.appendingPathComponent(".agents"),
            withDestinationURL: outsideRoot
        )

        let outcomes = await service().syncCompanionSkills()

        XCTAssertEqual(outcomes, [.init(directory: "vibe-bar", action: .leftAlone)])
        XCTAssertEqual(try SkillDirectoryHasher.hash(directory: outsideSkill), before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: outsideRoot.path), ["skills"])
        XCTAssertTrue(service().listBackups().isEmpty)
        let row = await service().skill(with: .local(directory: "vibe-bar"))
        XCTAssertNil(row)
    }

    func testHarnessFolderReachedThroughALinkIsNotWritten() async throws {
        let outsideClaude = FileManager.default.temporaryDirectory
            .appendingPathComponent("VibeBarCompanionClaude-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: outsideClaude) }
        try home.makeSkillDirectory(
            at: outsideClaude.appendingPathComponent("skills/vibe-bar", isDirectory: true),
            name: "vibe-bar"
        )
        try FileManager.default.createSymbolicLink(
            at: home.url.appendingPathComponent(".claude"),
            withDestinationURL: outsideClaude
        )

        let outcomes = await service().syncCompanionSkills()

        XCTAssertEqual(outcomes, [.init(directory: "vibe-bar", action: .installed)])
        let outsideEntry = outsideClaude.appendingPathComponent("skills/vibe-bar")
        XCTAssertEqual(SkillFileSystem.kind(of: outsideEntry), .directory)
        XCTAssertTrue(service().listBackups().isEmpty)
        let row = try await XCTUnwrapAsync(await service().skill(with: .local(directory: "vibe-bar")))
        XCTAssertNil(row.apps[.claude])
    }

    func testFailedLinkKeepsTheHarnessFolderInPlace() async throws {
        let claudeCopy = try home.makeSkillDirectory(
            at: home.appDirectory(.claude).appendingPathComponent("vibe-bar"),
            name: "vibe-bar",
            description: "My own copy",
            extraFiles: ["mine.md": "keep me"]
        )
        let originalHash = try SkillDirectoryHasher.hash(directory: claudeCopy)
        let service = service()
        await service.setCompanionLinkStep { _, _, _ in
            throw SkillError.writeOutsideAllowedRoots("forced by the test")
        }

        let outcomes = await service.syncCompanionSkills()

        XCTAssertEqual(outcomes, [.init(directory: "vibe-bar", action: .installed)])
        XCTAssertEqual(SkillFileSystem.kind(of: claudeCopy), .directory)
        XCTAssertEqual(try SkillDirectoryHasher.hash(directory: claudeCopy), originalHash)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: home.appDirectory(.claude).path),
            ["vibe-bar"],
            "nothing is left aside"
        )
        let row = try await XCTUnwrapAsync(await service.skill(with: .local(directory: "vibe-bar")))
        XCTAssertNil(row.apps[.claude])
        // The backup describes the folder it holds, not the bundled skill.
        let backups = service.listBackups()
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(backups[0].skill?.contentHash, originalHash)
        XCTAssertEqual(backups[0].skill?.description, "My own copy")
        XCTAssertNil(backups[0].skill?.companion)
    }

    // MARK: - Opt-out and checks

    func testUninstalledCompanionSkillStaysUninstalled() async throws {
        await service().syncCompanionSkills()
        try await service().uninstall(.local(directory: "vibe-bar"))

        let outcomes = await service().syncCompanionSkills()

        XCTAssertEqual(outcomes, [.init(directory: "vibe-bar", action: .optedOut)])
        XCTAssertEqual(SkillFileSystem.kind(of: home.ssot.appendingPathComponent("vibe-bar")), .missing)
    }

    func testRowLeftBehindByAFailedUninstallIsNotReinstalled() async throws {
        await service().syncCompanionSkills()
        let shared = home.ssot.appendingPathComponent("vibe-bar")
        // The shared folder refuses the removal of its files, so the
        // uninstall stops part-way and its row stays behind.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: shared.path)
        do {
            try await service().uninstall(.local(directory: "vibe-bar"))
            XCTFail("the removal was expected to fail")
        } catch {}
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shared.path)
        let leftOver = await service().skill(with: .local(directory: "vibe-bar"))
        XCTAssertNotNil(leftOver)
        try writeBundled(version: "v2")

        let outcomes = await service().syncCompanionSkills()

        XCTAssertEqual(outcomes, [.init(directory: "vibe-bar", action: .optedOut)])
        XCTAssertEqual(try skillText(at: shared), bundledText("v1"), "not updated either")

        // Nor once its folder is gone.
        try FileManager.default.removeItem(at: shared)
        let again = await service().syncCompanionSkills()
        XCTAssertEqual(again, [.init(directory: "vibe-bar", action: .optedOut)])
        XCTAssertEqual(SkillFileSystem.kind(of: shared), .missing)
    }

    func testExplicitInstallEndsTheOptOut() async throws {
        await service().syncCompanionSkills()
        try await service().uninstall(.local(directory: "vibe-bar"))
        let optedOut = await service().syncCompanionSkills()
        XCTAssertEqual(optedOut, [.init(directory: "vibe-bar", action: .optedOut)])

        try await service().installLocal(from: bundleRoot.appendingPathComponent("vibe-bar"), name: "vibe-bar")

        let outcomes = await service().syncCompanionSkills()
        XCTAssertNotEqual(outcomes, [.init(directory: "vibe-bar", action: .optedOut)])
        let row = try await XCTUnwrapAsync(await service().skill(with: .local(directory: "vibe-bar")))
        XCTAssertNotNil(row.companion)
    }

    func testUpdateCheckJudgesCompanionSkillsAgainstTheBundleWithoutTheNetwork() async throws {
        let fetcher = FakeRepoFetcher()
        let service = SkillsService(homeDirectory: home.path, fetcher: fetcher, companionSkills: bundled())
        await service.syncCompanionSkills()

        let states = await service.checkForUpdates()

        XCTAssertEqual(states.map(\.status), [.upToDate])
        XCTAssertEqual(fetcher.downloadCount, 0)
    }

    // MARK: - The shipped skills

    func testBundledCompanionSkillsLoadFromTheModuleResourceBundle() throws {
        let root = try XCTUnwrap(CompanionSkillCatalog.resourceRoot())
        XCTAssertTrue(root.path.contains("VibeBar_VibeBarCore.bundle"), root.path)
        let skills = CompanionSkillCatalog.bundled()
        XCTAssertEqual(skills.map(\.directory), ["vibe-bar", "vibe-bar-memory"])
        for skill in skills {
            let frontmatter = SkillFrontmatterParser.parse(contentsOf: skill.source.appendingPathComponent("SKILL.md"))
            XCTAssertEqual(frontmatter.name, skill.directory)
            XCTAssertFalse(frontmatter.description?.isEmpty ?? true)
        }
    }

    func testMemorySkillAdvertisesLastingLearningAndTaskCorrections() throws {
        let skill = try XCTUnwrap(CompanionSkillCatalog.bundled().first { $0.directory == "vibe-bar-memory" })
        let url = skill.source.appendingPathComponent("SKILL.md")
        let description = try XCTUnwrap(SkillFrontmatterParser.parse(contentsOf: url).description)
        for trigger in ["a verified fact", "a decision", "a runbook", "a failure and its cause",
                        "a user preference", "unfinished work", "task-only corrections"] {
            XCTAssertTrue(description.contains(trigger), trigger)
        }
        let body = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(body.contains("in the same turn when the user states a lasting preference"))
        XCTAssertTrue(body.contains("Reassess them in `memory.wrapup`"))
    }

    func testMemorySkillListsEveryWriteResultAction() throws {
        let skill = try XCTUnwrap(CompanionSkillCatalog.bundled().first { $0.directory == "vibe-bar-memory" })
        let text = try String(contentsOf: skill.source.appendingPathComponent("SKILL.md"), encoding: .utf8)
        for action in MemoryWriteResult.Action.allCases {
            XCTAssertTrue(text.contains("`\(action.rawValue)`"), "vibe-bar-memory does not mention `\(action.rawValue)`")
        }
        XCTAssertLessThan(text.split(separator: "\n", omittingEmptySubsequences: false).count, 150)
    }

    /// The bundled folder is the only copy in the repository. A second copy
    /// anywhere under `docs/` (where the skill used to live) must match it
    /// byte for byte, so the two can never drift.
    func testRepositoryKeepsOneCopyOfEachCompanionSkill() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let canonical = repoRoot.appendingPathComponent("Sources/VibeBarCore/CompanionSkills", isDirectory: true)
        let docs = repoRoot.appendingPathComponent("docs", isDirectory: true)
        let enumerator = FileManager.default.enumerator(at: docs, includingPropertiesForKeys: nil)
        var copies: [URL] = []
        while let url = enumerator?.nextObject() as? URL {
            if url.lastPathComponent == "SKILL.md",
               CompanionSkillCatalog.directoryNames.contains(url.deletingLastPathComponent().lastPathComponent) {
                copies.append(url)
            }
        }
        for copy in copies {
            let name = copy.deletingLastPathComponent().lastPathComponent
            XCTAssertEqual(
                try Data(contentsOf: copy),
                try Data(contentsOf: canonical.appendingPathComponent("\(name)/SKILL.md")),
                "\(copy.path) drifted from the bundled companion skill"
            )
        }
        for name in CompanionSkillCatalog.directoryNames {
            let source = canonical.appendingPathComponent(name, isDirectory: true)
            let shipped = try XCTUnwrap(CompanionSkillCatalog.bundled().first { $0.directory == name })
            XCTAssertEqual(
                try SkillDirectoryHasher.hash(directory: source),
                try SkillDirectoryHasher.hash(directory: shipped.source),
                "the resource bundle is stale; rebuild"
            )
        }
    }

    // MARK: - Helpers

    private func service() -> SkillsService {
        SkillsService(homeDirectory: home.path, fetcher: FakeRepoFetcher(), companionSkills: bundled())
    }

    private func bundled() -> [BundledCompanionSkill] {
        [BundledCompanionSkill(directory: "vibe-bar", source: bundleRoot.appendingPathComponent("vibe-bar"))]
    }

    private func bundledText(_ version: String) -> String {
        "---\nname: vibe-bar\ndescription: Companion skill \(version)\n---\n\n# Vibe Bar \(version)\n"
    }

    private func writeBundled(version: String) throws {
        try home.write(bundledText(version), to: bundleRoot.appendingPathComponent("vibe-bar/SKILL.md"))
    }

    private func skillText(at directory: URL) throws -> String {
        try String(contentsOf: directory.appendingPathComponent("SKILL.md"), encoding: .utf8)
    }
}

extension CompanionSkillSyncOutcome: CustomStringConvertible {
    public var description: String { "\(directory): \(action.rawValue)" }
}
