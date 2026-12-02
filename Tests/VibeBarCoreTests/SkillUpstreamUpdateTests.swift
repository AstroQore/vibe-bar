import XCTest
@testable import VibeBarCore

/// Upstream update checks and updates. Nothing here touches the network or
/// the real home: repositories are `UpstreamFakeFetcher` trees (scanned by
/// the real scanner), and the one test of the real fetcher answers every
/// request from a `URLProtocol` stub.
final class SkillUpstreamUpdateTests: XCTestCase {
    private static let shaA = String(repeating: "a", count: 40)
    private static let shaB = String(repeating: "b", count: 40)

    // MARK: - Recording the source

    func testInstallRecordsTheUpstreamBaseline() async throws {
        let home = try SkillTestHome()
        let fetcher = UpstreamFakeFetcher()
        fetcher.setRepo("acme/one", branch: "main", commit: Self.shaA, skills: [
            "skills/alpha": ["SKILL.md": Self.frontmatter("Alpha"), "ref.md": "v1"],
        ])
        let service = SkillsService(homeDirectory: home.path, fetcher: fetcher)

        let installed = try await Self.installAll(from: "acme/one", service: service)
        let alpha = try XCTUnwrap(installed.first)

        let record = try XCTUnwrap(alpha.upstream)
        XCTAssertEqual(record.repoPath, "skills/alpha")
        XCTAssertEqual(record.commit, Self.shaA)
        XCTAssertEqual(record.contentHash, try SkillDirectoryHasher.hash(directory: home.ssot.appendingPathComponent("alpha")))
        XCTAssertEqual(alpha.repoBranch, "main")

        // It survives a round trip through skills.json.
        let stored = await SkillsStore(homeDirectory: home.path).skill(with: alpha.id)
        XCTAssertEqual(stored?.upstream, record)
    }

    func testRegistryWithoutUpstreamFieldsStillDecodes() throws {
        let json = #"""
        {"schemaVersion":2,"discoverRepos":[],"skills":[{"id":"acme/one:alpha","name":"Alpha",
        "directory":"alpha","repoBranch":"main","installedAt":0,"contentHash":"abc","apps":{}}]}
        """#
        let storage = try JSONDecoder().decode(SkillsStore.Storage.self, from: Data(json.utf8))
        XCTAssertEqual(storage.skills.count, 1)
        XCTAssertNil(storage.skills[0].upstream)
        XCTAssertNil(storage.updateCheckedAt)

        // A garbled record costs the row its baseline, not the row itself.
        let garbled = json.replacingOccurrences(of: #""apps":{}"#, with: #""apps":{},"upstream":{"commit":7}"#)
        let lossy = try JSONDecoder().decode(SkillsStore.Storage.self, from: Data(garbled.utf8))
        XCTAssertEqual(lossy.skills.count, 1)
        XCTAssertNil(lossy.skills[0].upstream)
        XCTAssertGreaterThanOrEqual(SkillsStore.currentSchemaVersion, 3)
    }

    // MARK: - Legacy rows

    func testLegacyRowsAreBackFilledOnlyWhenTheBaselineIsProvable() async throws {
        let home = try SkillTestHome()
        let fetcher = UpstreamFakeFetcher()
        fetcher.setRepo("acme/one", branch: "main", commit: Self.shaA, skills: [
            "skills/same": ["SKILL.md": Self.frontmatter("Same"), "ref.md": "v1"],
            "skills/edited": ["SKILL.md": Self.frontmatter("Edited"), "ref.md": "v1"],
            "skills/ambiguous": ["SKILL.md": Self.frontmatter("Ambiguous"), "ref.md": "v1"],
        ])
        let service = SkillsService(homeDirectory: home.path, fetcher: fetcher)
        _ = try await Self.installAll(from: "acme/one", service: service)
        let store = await service.store
        // Every row loses its upstream record, standing in for a registry
        // written before update checks existed.
        for directory in ["same", "edited", "ambiguous"] {
            let stored = await store.skill(directory: directory)
            var row = try XCTUnwrap(stored)
            row.upstream = nil
            try await store.upsert(row)
        }
        // "edited": the copy changed here, upstream did not.
        try home.write("mine", to: home.ssot.appendingPathComponent("edited/ref.md"))
        // "ambiguous": the copy and upstream both differ from what the row
        // recorded, so nobody can say which side moved.
        try home.write("mine", to: home.ssot.appendingPathComponent("ambiguous/ref.md"))
        fetcher.setFile("acme/one", path: "skills/ambiguous", name: "ref.md", contents: "v2")
        fetcher.setCommit("acme/one", Self.shaB)

        let states = try await Self.statesByName(service.checkForUpdates())

        XCTAssertEqual(states["Same"]?.status, .upToDate)
        XCTAssertEqual(states["Edited"]?.status, .locallyModified)
        XCTAssertEqual(states["Ambiguous"]?.status, .baselineUnknown)
        XCTAssertEqual(states["Ambiguous"]?.updateAvailable, false, "Never reported as an update")
        let same = await store.skill(directory: "same")
        let edited = await store.skill(directory: "edited")
        let ambiguous = await store.skill(directory: "ambiguous")
        XCTAssertEqual(same?.upstream?.commit, Self.shaB)
        XCTAssertEqual(same?.upstream?.repoPath, "skills/same")
        XCTAssertNotNil(edited?.upstream, "Provable: the copy once matched today's upstream")
        XCTAssertNil(ambiguous?.upstream, "Not provable, so nothing is recorded")

        // An ambiguous row is not updated on a plain click.
        await XCTAssertThrowsErrorAsync(try await service.update(.repo(owner: "acme", repo: "one", directory: "ambiguous"))) {
            XCTAssertEqual($0 as? SkillError, .localChangesWouldBeOverwritten("ambiguous"))
        }
    }

    // MARK: - Status matrix

    func testEveryStatusFromOneDownload() async throws {
        let home = try SkillTestHome()
        let fetcher = UpstreamFakeFetcher()
        fetcher.setRepo("acme/one", branch: "main", commit: Self.shaA, skills: [
            "skills/current": ["SKILL.md": Self.frontmatter("Current"), "ref.md": "v1"],
            "skills/moved": ["SKILL.md": Self.frontmatter("Moved"), "ref.md": "v1"],
            "skills/edited": ["SKILL.md": Self.frontmatter("Edited"), "ref.md": "v1"],
            "skills/both": ["SKILL.md": Self.frontmatter("Both"), "ref.md": "v1"],
            "skills/gone": ["SKILL.md": Self.frontmatter("Gone"), "ref.md": "v1"],
        ])
        let service = SkillsService(homeDirectory: home.path, fetcher: fetcher)
        _ = try await Self.installAll(from: "acme/one", service: service)
        let downloadsAfterInstall = fetcher.downloadCount

        fetcher.setFile("acme/one", path: "skills/moved", name: "ref.md", contents: "v2")
        fetcher.setFile("acme/one", path: "skills/both", name: "ref.md", contents: "v2")
        fetcher.removeSkill("acme/one", path: "skills/gone")
        fetcher.setCommit("acme/one", Self.shaB)
        try home.write("mine", to: home.ssot.appendingPathComponent("edited/ref.md"))
        try home.write("mine", to: home.ssot.appendingPathComponent("both/ref.md"))

        let states = try await Self.statesByName(service.checkForUpdates())

        XCTAssertEqual(states["Current"]?.status, .upToDate)
        XCTAssertEqual(states["Moved"]?.status, .updateAvailable)
        XCTAssertEqual(states["Edited"]?.status, .locallyModified)
        XCTAssertEqual(states["Both"]?.status, .locallyModifiedWithUpdate)
        XCTAssertEqual(states["Gone"]?.status, .upstreamRemoved)
        XCTAssertEqual(states["Moved"]?.upstreamCommit, Self.shaB)
        XCTAssertEqual(fetcher.downloadCount - downloadsAfterInstall, 1, "Five skills, one repository, one archive")
        XCTAssertEqual(fetcher.commitLookups, 1)
        let snapshot = await service.lastUpdateCheck()
        XCTAssertNotNil(snapshot.checkedAt)
        XCTAssertEqual(snapshot.states.count, 5)

        // An accepted local edit moves the local baseline, not the upstream
        // one: the copy still differs from what the repository shipped.
        _ = try await service.acceptLocalChanges(.repo(owner: "acme", repo: "one", directory: "edited"))
        let again = try await Self.statesByName(service.checkForUpdates())
        XCTAssertEqual(again["Edited"]?.status, .locallyModified)
    }

    func testAnUnmovedCommitSkipsTheDownloadAndGroupsByRepository() async throws {
        let home = try SkillTestHome()
        let fetcher = UpstreamFakeFetcher()
        fetcher.setRepo("acme/one", branch: "main", commit: Self.shaA, skills: [
            "skills/alpha": ["SKILL.md": Self.frontmatter("Alpha")],
            "skills/beta": ["SKILL.md": Self.frontmatter("Beta")],
        ])
        fetcher.setRepo("acme/two", branch: "main", commit: Self.shaA, skills: [
            "gamma": ["SKILL.md": Self.frontmatter("Gamma")],
        ])
        let service = SkillsService(homeDirectory: home.path, fetcher: fetcher)
        _ = try await Self.installAll(from: "acme/one", service: service)
        _ = try await Self.installAll(from: "acme/two", service: service)
        let downloads = fetcher.downloadCount

        let first = try await Self.statesByName(service.checkForUpdates())
        XCTAssertEqual(first.values.map(\.status), [.upToDate, .upToDate, .upToDate])
        XCTAssertEqual(fetcher.downloadCount, downloads, "Nothing moved, so no archive is fetched")
        XCTAssertEqual(fetcher.commitLookups, 2, "One lookup per repository, not per skill")

        // The second lookup sends the ETag the first one got back.
        _ = await service.checkForUpdates()
        XCTAssertEqual(fetcher.etagsSent.suffix(2).sorted(), ["\"etag-acme/one\"", "\"etag-acme/two\""])
        XCTAssertEqual(fetcher.downloadCount, downloads)

        // One branch moves: one archive, for that repository only.
        fetcher.setCommit("acme/one", Self.shaB)
        _ = await service.checkForUpdates()
        XCTAssertEqual(fetcher.downloadCount, downloads + 1)
        XCTAssertEqual(fetcher.downloadedSlugs.last, "acme/one")
    }

    // MARK: - Unknown is not "no update"

    func testANetworkFailureIsUnknownAndIsNotRemembered() async throws {
        let home = try SkillTestHome()
        let fetcher = UpstreamFakeFetcher()
        fetcher.setRepo("acme/one", branch: "main", commit: nil, skills: [
            "skills/alpha": ["SKILL.md": Self.frontmatter("Alpha"), "ref.md": "v1"],
        ])
        let service = SkillsService(homeDirectory: home.path, fetcher: fetcher)
        _ = try await Self.installAll(from: "acme/one", service: service)
        let recorded = await service.skill(with: .repo(owner: "acme", repo: "one", directory: "alpha"))?.upstream
        fetcher.setFile("acme/one", path: "skills/alpha", name: "ref.md", contents: "v2")
        fetcher.downloadError = URLError(.notConnectedToInternet)

        let offline = await service.checkForUpdates()

        XCTAssertEqual(offline.map(\.status), [.unavailable(.network)])
        XCTAssertEqual(offline.map(\.updateAvailable), [false])
        let afterFailure = await service.skill(with: .repo(owner: "acme", repo: "one", directory: "alpha"))?.upstream
        XCTAssertEqual(afterFailure, recorded, "A failed check records nothing")

        fetcher.downloadError = nil
        let online = await service.checkForUpdates()
        XCTAssertEqual(online.map(\.status), [.updateAvailable], "The next check asks again rather than reusing the failure")
    }

    func testRateLimitBacksOffInsteadOfRetrying() async throws {
        let home = try SkillTestHome()
        let fetcher = UpstreamFakeFetcher()
        for slug in ["acme/one", "acme/two"] {
            fetcher.setRepo(slug, branch: "main", commit: Self.shaA, skills: [
                "x-\(slug.split(separator: "/")[1])": ["SKILL.md": Self.frontmatter("S-\(slug)")],
            ])
        }
        let service = SkillsService(homeDirectory: home.path, fetcher: fetcher)
        _ = try await Self.installAll(from: "acme/one", service: service)
        _ = try await Self.installAll(from: "acme/two", service: service)
        let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        await service.setClock { clock.now }
        let downloads = fetcher.downloadCount
        let resetAt = clock.now.addingTimeInterval(600)
        fetcher.commitError = SkillUpstreamError.rateLimited(retryAfter: resetAt)

        let limited = await service.checkForUpdates()
        XCTAssertEqual(limited.map(\.status), Array(repeating: .unavailable(.rateLimited(retryAfter: resetAt)), count: 2))
        XCTAssertEqual(fetcher.commitLookups, 1, "The first 403 stops the pass")
        XCTAssertEqual(fetcher.downloadCount, downloads, "No archive fallback while limited")

        // Asking again before the reset sends nothing at all.
        fetcher.commitError = nil
        _ = await service.checkForUpdates()
        XCTAssertEqual(fetcher.commitLookups, 1)

        clock.advance(by: 601)
        let recovered = await service.checkForUpdates()
        XCTAssertEqual(recovered.map(\.status), [.upToDate, .upToDate])
        XCTAssertEqual(fetcher.commitLookups, 3)
    }

    func testUnreachableRepositoryUnknownSourceAndUnreadableCopy() async throws {
        let home = try SkillTestHome()
        let fetcher = UpstreamFakeFetcher()
        fetcher.setRepo("acme/one", branch: "main", commit: Self.shaA, skills: [
            "skills/alpha": ["SKILL.md": Self.frontmatter("Alpha")],
            "skills/beta": ["SKILL.md": Self.frontmatter("Beta")],
        ])
        let service = SkillsService(homeDirectory: home.path, fetcher: fetcher)
        _ = try await Self.installAll(from: "acme/one", service: service)
        // A row whose owner can never form a request.
        let odd = try home.makeSSOTSkill("odd")
        try await service.store.upsert(Skill(
            id: .repo(owner: "bad owner", repo: "x", directory: "odd"),
            name: "Odd",
            directory: "odd",
            installedAt: Date(),
            contentHash: try SkillDirectoryHasher.hash(directory: odd)
        ))
        try FileManager.default.removeItem(at: home.ssot.appendingPathComponent("beta"))
        fetcher.commitError = SkillUpstreamError.repositoryUnreachable(status: 404)

        let states = try await Self.statesByName(service.checkForUpdates())

        XCTAssertEqual(states["Alpha"]?.status, .unavailable(.repositoryUnreachable))
        XCTAssertEqual(states["Beta"]?.status, .unavailable(.localCopyUnreadable))
        XCTAssertEqual(states["Odd"]?.status, .unavailable(.sourceUnknown))
        XCTAssertEqual(fetcher.downloadCount, 1, "Only the install downloaded")
    }

    func testARateLimitLaterInThePassStopsArchivesQueuedEarlier() async throws {
        let home = try SkillTestHome()
        let fetcher = UpstreamFakeFetcher()
        fetcher.setRepo("acme/aaa", branch: "main", commit: Self.shaA, skills: [
            "first": ["SKILL.md": Self.frontmatter("First"), "ref.md": "v1"],
        ])
        fetcher.setRepo("acme/zzz", branch: "main", commit: Self.shaA, skills: [
            "last": ["SKILL.md": Self.frontmatter("Last")],
        ])
        let service = SkillsService(homeDirectory: home.path, fetcher: fetcher)
        _ = try await Self.installAll(from: "acme/aaa", service: service)
        _ = try await Self.installAll(from: "acme/zzz", service: service)
        let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        await service.setClock { clock.now }
        let recorded = await service.skill(with: .repo(owner: "acme", repo: "aaa", directory: "first"))?.upstream
        let downloads = fetcher.downloadCount
        // "acme/aaa" sorts first and has moved, so it is queued for an
        // archive before "acme/zzz" answers with a rate limit.
        fetcher.setFile("acme/aaa", path: "first", name: "ref.md", contents: "v2")
        fetcher.setCommit("acme/aaa", Self.shaB)
        let resetAt = clock.now.addingTimeInterval(900)
        fetcher.setCommitError(SkillUpstreamError.rateLimited(retryAfter: resetAt), for: "acme/zzz")

        let states = try await Self.statesByName(service.checkForUpdates())

        XCTAssertEqual(fetcher.lookedUpRefs, ["acme/aaa@main", "acme/zzz@main"])
        XCTAssertEqual(fetcher.downloadCount, downloads, "No archive starts once the pass was rate limited")
        XCTAssertEqual(states["First"]?.status, .unavailable(.rateLimited(retryAfter: resetAt)))
        XCTAssertEqual(states["Last"]?.status, .unavailable(.rateLimited(retryAfter: resetAt)))
        XCTAssertEqual(states["First"]?.updateAvailable, false)
        let afterLimit = await service.skill(with: .repo(owner: "acme", repo: "aaa", directory: "first"))?.upstream
        XCTAssertEqual(afterLimit, recorded, "A held-back repository records no baseline")
    }

    func testRepositoryNamesFoldCaseButBranchesDoNot() async throws {
        let home = try SkillTestHome()
        let fetcher = UpstreamFakeFetcher()
        fetcher.setRepo("acme/one", branch: "main", commit: Self.shaA, skills: [
            "alpha": ["SKILL.md": Self.frontmatter("Alpha")],
            "beta": ["SKILL.md": Self.frontmatter("Beta")],
            "gamma": ["SKILL.md": Self.frontmatter("Gamma")],
        ])
        let service = SkillsService(homeDirectory: home.path, fetcher: fetcher)
        let installed = try await Self.installAll(from: "acme/one", service: service)
        let store = await service.store
        // Beta tracks a branch that differs from alpha's only in case.
        var beta = try XCTUnwrap(installed.first { $0.directory == "beta" })
        beta.repoBranch = "Main"
        try await store.upsert(beta)
        // Gamma names the same repository and branch as alpha, spelled in
        // another case — one repository to GitHub.
        var gamma = try XCTUnwrap(installed.first { $0.directory == "gamma" })
        gamma.id = .repo(owner: "ACME", repo: "One", directory: "gamma")
        try await store.upsert(gamma)

        _ = await service.checkForUpdates()

        XCTAssertEqual(fetcher.commitLookups, 2, "main and Main are two refs; ACME/One@main is acme/one@main")
        XCTAssertTrue(fetcher.lookedUpRefs.contains { $0.hasSuffix("@Main") })
        XCTAssertTrue(fetcher.lookedUpRefs.contains { $0.hasSuffix("@main") })

        // Each ref keeps its own ETag: the second pass sends both, unmixed.
        _ = await service.checkForUpdates()
        XCTAssertEqual(
            fetcher.etagsSent.suffix(2).sorted(),
            ["\"etag-acme/one\"", "\"etag-acme/one@Main\""]
        )
        XCTAssertEqual(SkillsService.upstreamKey(for: SkillRepoRef("ACME/One@Main")!), "acme/one@Main")
        XCTAssertEqual(SkillsService.upstreamKey(for: SkillRepoRef("ACME/One")!), "acme/one")
    }

    // MARK: - Updating

    func testUpdateRefusesLocalChangesUntilToldAndBacksThemUp() async throws {
        let home = try SkillTestHome()
        let fetcher = UpstreamFakeFetcher()
        fetcher.setRepo("acme/one", branch: "main", commit: Self.shaA, skills: [
            "skills/alpha": ["SKILL.md": Self.frontmatter("Alpha"), "ref.md": "v1"],
        ])
        let service = SkillsService(homeDirectory: home.path, fetcher: fetcher)
        let discovered = await service.discoverSkills(from: [SkillRepoRef("acme/one")!])
        let installed = try await service.install(discovered[0], enableFor: [.claude], method: .copy)
        await service.clearDiscoveryStaging()
        let sharedRef = home.ssot.appendingPathComponent("alpha/ref.md")
        try home.write("my edit", to: sharedRef)
        fetcher.setFile("acme/one", path: "skills/alpha", name: "ref.md", contents: "v2")
        fetcher.setCommit("acme/one", Self.shaB)
        let states = await service.checkForUpdates()
        XCTAssertEqual(states.map(\.status), [.locallyModifiedWithUpdate])

        await XCTAssertThrowsErrorAsync(try await service.update(installed.id)) {
            XCTAssertEqual($0 as? SkillError, .localChangesWouldBeOverwritten("alpha"))
        }
        XCTAssertEqual(home.contents(of: sharedRef), "my edit", "Refused means untouched")
        XCTAssertTrue(service.listBackups().isEmpty)
        let bulk = await service.updateAllWithoutLocalChanges()
        XCTAssertTrue(bulk.updated.isEmpty, "Update All never takes an edited skill")
        XCTAssertEqual(home.contents(of: sharedRef), "my edit")

        let updated = try await service.update(installed.id, overwritingLocalChanges: true)

        XCTAssertEqual(home.contents(of: sharedRef), "v2")
        let backups = service.listBackups()
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(home.contents(of: backups[0].url.appendingPathComponent("skill/ref.md")), "my edit")
        let hash = try SkillDirectoryHasher.hash(directory: home.ssot.appendingPathComponent("alpha"))
        XCTAssertEqual(updated.contentHash, hash)
        XCTAssertEqual(updated.upstream?.contentHash, hash)
        XCTAssertEqual(updated.upstream?.commit, Self.shaB)
        // The managed copy in Claude's folder follows the update.
        let claudeCopy = home.appDirectory(.claude).appendingPathComponent("alpha")
        XCTAssertEqual(home.contents(of: claudeCopy.appendingPathComponent("ref.md")), "v2")
        XCTAssertEqual(updated.apps[.claude]?.contentHashAtCopy, try SkillDirectoryHasher.hash(directory: claudeCopy))
        let settled = await service.lastUpdateCheck()
        XCTAssertEqual(settled.states.map(\.status), [.upToDate])
    }

    func testEditsAfterAnUpdateAreNotUndoneByTheNextCheckOrSync() async throws {
        let home = try SkillTestHome()
        let fetcher = UpstreamFakeFetcher()
        fetcher.setRepo("acme/one", branch: "main", commit: Self.shaA, skills: [
            "skills/alpha": ["SKILL.md": Self.frontmatter("Alpha"), "ref.md": "v1"],
            "skills/beta": ["SKILL.md": Self.frontmatter("Beta"), "ref.md": "v1"],
        ])
        let service = SkillsService(homeDirectory: home.path, fetcher: fetcher)
        let discovered = await service.discoverSkills(from: [SkillRepoRef("acme/one")!])
        for skill in discovered { _ = try await service.install(skill, enableFor: [.claude], method: .copy) }
        await service.clearDiscoveryStaging()
        fetcher.setFile("acme/one", path: "skills/alpha", name: "ref.md", contents: "v2")
        fetcher.setFile("acme/one", path: "skills/beta", name: "ref.md", contents: "v2")
        fetcher.setCommit("acme/one", Self.shaB)
        _ = await service.checkForUpdates()

        let bulk = await service.updateAllWithoutLocalChanges()
        XCTAssertEqual(Set(bulk.updated.map(\.directory)), ["alpha", "beta"])

        // The user edits the freshly updated copy, then everything syncs.
        let sharedRef = home.ssot.appendingPathComponent("alpha/ref.md")
        try home.write("edited after update", to: sharedRef)
        _ = await service.installedSkills()
        let states = try await Self.statesByName(service.checkForUpdates())
        _ = await service.installedSkills()

        XCTAssertEqual(states["Alpha"]?.status, .locallyModified)
        XCTAssertEqual(states["Beta"]?.status, .upToDate)
        XCTAssertEqual(home.contents(of: sharedRef), "edited after update")
        let afterBulk = await service.updateAllWithoutLocalChanges()
        XCTAssertTrue(afterBulk.updated.isEmpty)
        XCTAssertEqual(home.contents(of: sharedRef), "edited after update")
    }

    func testUpdateAllTakesOnlyTheRowsItReserved() async throws {
        let home = try SkillTestHome()
        let fetcher = UpstreamFakeFetcher()
        fetcher.setRepo("acme/one", branch: "main", commit: Self.shaA, skills: [
            "skills/alpha": ["SKILL.md": Self.frontmatter("Alpha"), "ref.md": "v1"],
            "skills/beta": ["SKILL.md": Self.frontmatter("Beta"), "ref.md": "v1"],
        ])
        let service = SkillsService(homeDirectory: home.path, fetcher: fetcher)
        let installed = try await Self.installAll(from: "acme/one", service: service)
        fetcher.setFile("acme/one", path: "skills/alpha", name: "ref.md", contents: "v2")
        fetcher.setFile("acme/one", path: "skills/beta", name: "ref.md", contents: "v2")
        fetcher.setCommit("acme/one", Self.shaB)
        _ = await service.checkForUpdates()

        let candidates = await service.safeUpdateCandidateIDs()
        XCTAssertEqual(Set(candidates), Set(installed.map(\.id)))

        // Beta is busy with a per-row action, so the page reserves only Alpha.
        let alpha = try XCTUnwrap(installed.first { $0.directory == "alpha" })
        let bulk = await service.updateAllWithoutLocalChanges(only: [alpha.id])

        XCTAssertEqual(bulk.updated, [alpha.id])
        XCTAssertEqual(home.contents(of: home.ssot.appendingPathComponent("alpha/ref.md")), "v2")
        XCTAssertEqual(home.contents(of: home.ssot.appendingPathComponent("beta/ref.md")), "v1", "Not reserved, not touched")
        let remaining = await service.safeUpdateCandidateIDs()
        XCTAssertEqual(remaining.map(\.directory), ["beta"])
    }

    func testBaselineUnknownIsNeverSummarisedAsUpToDate() {
        func state(_ status: SkillUpdateStatus) -> SkillUpdateState {
            SkillUpdateState(id: .repo(owner: "acme", repo: "one", directory: "x"), name: "X", localHash: nil, remoteHash: nil, status: status)
        }
        XCTAssertEqual(
            SkillUpdateCheckSummary(states: [state(.upToDate), state(.baselineUnknown)]),
            .inconclusive(unavailable: 0, baselineUnknown: 1)
        )
        XCTAssertEqual(
            SkillUpdateCheckSummary(states: [state(.baselineUnknown), state(.unavailable(.network))]),
            .inconclusive(unavailable: 1, baselineUnknown: 1)
        )
        XCTAssertEqual(SkillUpdateCheckSummary(states: [state(.upToDate), state(.locallyModified)]), .allUpToDate)
        XCTAssertEqual(
            SkillUpdateCheckSummary(states: [state(.baselineUnknown), state(.updateAvailable)]),
            .updatesAvailable(1)
        )
        XCTAssertEqual(
            SkillUpdateCheckSummary(states: [state(.unavailable(.rateLimited(retryAfter: nil))), state(.updateAvailable)]),
            .rateLimited
        )
    }

    func testLinkedAndSourcelessSkillsTakeNoPart() async throws {
        let home = try SkillTestHome()
        let fetcher = UpstreamFakeFetcher()
        let service = SkillsService(homeDirectory: home.path, fetcher: fetcher)
        let staging = try home.makeSkillDirectory(at: home.url.appendingPathComponent("staging/solo"))
        let local = try await service.installLocal(from: staging, name: "solo")
        let receipt = SkillLinkReceipt(
            target: "/Users/example/checkouts/linked",
            resolvedPath: "/Users/example/checkouts/linked",
            device: 1,
            inode: 2,
            confirmedAt: Date()
        )
        let linked = Skill(
            id: .repo(owner: "acme", repo: "one", directory: "linked"),
            name: "Linked",
            directory: "linked",
            installedAt: Date(),
            origin: .linked(receipt)
        )
        try await service.store.upsert(linked)

        XCTAssertEqual(local.upstreamEligibility, .noSource)
        XCTAssertEqual(linked.upstreamEligibility, .linked)
        let states = await service.checkForUpdates()
        XCTAssertTrue(states.isEmpty)
        XCTAssertEqual(fetcher.commitLookups, 0)
        XCTAssertEqual(fetcher.downloadCount, 0)
        await XCTAssertThrowsErrorAsync(try await service.update(linked.id)) {
            XCTAssertEqual($0 as? SkillError, .linkedSkillUnsupported("linked"))
        }
        await XCTAssertThrowsErrorAsync(try await service.update(local.id)) {
            XCTAssertEqual($0 as? SkillError, .notRepositoryBacked(local.id))
        }
    }

    func testImportKeepsAnUpstreamRecordTheScanCannotSee() async throws {
        let home = try SkillTestHome()
        let fetcher = UpstreamFakeFetcher()
        fetcher.setRepo("acme/one", branch: "main", commit: Self.shaA, skills: [
            "skills/alpha": ["SKILL.md": Self.frontmatter("Alpha")],
        ])
        let service = SkillsService(homeDirectory: home.path, fetcher: fetcher)
        let installed = try await Self.installAll(from: "acme/one", service: service)
        var scanned = installed[0]
        scanned.upstream = nil
        let report = SkillImportReport(adopted: [scanned], unmanagedDirectories: [], unrecognized: [], conflicts: [])

        _ = try await service.importAdopted(report)

        let row = await service.skill(with: installed[0].id)
        XCTAssertEqual(row?.upstream, installed[0].upstream)
    }

    // MARK: - The real fetcher, against a stub

    func testRealFetcherAsksWithETagAndReadsTheArchiveCommit() async throws {
        let home = try SkillTestHome()
        UpstreamStubURLProtocol.reset()
        var zip = RawZipBuilder()
        zip.entries = [
            .directory("one-main"),
            .file("one-main/skills/alpha/SKILL.md", Self.frontmatter("Alpha")),
        ]
        zip.comment = Data(Self.shaA.utf8)
        let archive = zip.build()
        UpstreamStubURLProtocol.handler = { request in
            let url = try XCTUnwrap(request.url)
            if url.host == "api.github.com" {
                XCTAssertEqual(url.path, "/repos/acme/one/commits/main")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/vnd.github.sha")
                XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
                XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
                if request.value(forHTTPHeaderField: "If-None-Match") == "\"e1\"" {
                    return (304, [:], Data())
                }
                return (200, ["ETag": "\"e1\""], Data(Self.shaA.utf8))
            }
            XCTAssertEqual(url.host, "github.com")
            return (200, ["Content-Type": "application/zip"], archive)
        }
        let fetcher = Self.stubbedFetcher()

        let head = try await fetcher.latestCommit(SkillRepoRef("acme/one@main")!, ifNoneMatch: nil)
        XCTAssertEqual(head, .commit(sha: Self.shaA, etag: "\"e1\""))
        let again = try await fetcher.latestCommit(SkillRepoRef("acme/one@main")!, ifNoneMatch: "\"e1\"")
        XCTAssertEqual(again, .notModified)

        let download = try await fetcher.downloadRevision(SkillRepoRef("acme/one@main")!, into: home.url.appendingPathComponent("dl"))
        XCTAssertEqual(download.commit, Self.shaA)
        XCTAssertEqual(download.resolvedBranch, "main")
        XCTAssertTrue(UpstreamStubURLProtocol.hosts.allSatisfy { ["api.github.com", "github.com"].contains($0) })
    }

    func testAMaliciousArchiveIsRefusedOnUpdate() async throws {
        let home = try SkillTestHome()
        let fake = UpstreamFakeFetcher()
        fake.setRepo("acme/one", branch: "main", commit: Self.shaA, skills: [
            "skills/alpha": ["SKILL.md": Self.frontmatter("Alpha"), "ref.md": "v1"],
        ])
        let installer = SkillsService(homeDirectory: home.path, fetcher: fake)
        let installed = try await Self.installAll(from: "acme/one", service: installer)
        let before = home.lstatSnapshot(under: home.url)

        UpstreamStubURLProtocol.reset()
        var zip = RawZipBuilder()
        zip.entries = [
            .file("one-main/skills/alpha/SKILL.md", Self.frontmatter("Alpha")),
            .file("one-main/skills/alpha/../../../../escape.txt", "owned"),
        ]
        let archive = zip.build()
        UpstreamStubURLProtocol.handler = { _ in (200, [:], archive) }
        let service = SkillsService(homeDirectory: home.path, fetcher: Self.stubbedFetcher())

        await XCTAssertThrowsErrorAsync(try await service.update(installed[0].id, overwritingLocalChanges: true)) {
            XCTAssertTrue($0 is SkillArchiveError, "\($0)")
        }
        XCTAssertEqual(home.lstatSnapshot(under: home.url), before, "Nothing under the home moved")
        XCTAssertEqual(home.contents(of: home.ssot.appendingPathComponent("alpha/ref.md")), "v1")
        XCTAssertTrue(service.listBackups().isEmpty)
    }

    func testCommitResponsesAreReadStrictly() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func read(_ status: Int, _ headers: [String: String] = [:], _ body: String = "") throws -> SkillUpstreamHead {
            try SkillRepoFetcher.interpretCommitResponse(status: status, headers: headers, body: Data(body.utf8), now: now)
        }
        XCTAssertEqual(try read(200, ["etag": "W/\"x\""], Self.shaA.uppercased() + "\n"), .commit(sha: Self.shaA, etag: "W/\"x\""))
        XCTAssertEqual(try read(304), .notModified)
        XCTAssertThrowsError(try read(200, [:], "<html>")) { XCTAssertEqual($0 as? SkillUpstreamError, .malformedResponse) }
        XCTAssertThrowsError(try read(403, ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1800000900"])) {
            XCTAssertEqual($0 as? SkillUpstreamError, .rateLimited(retryAfter: Date(timeIntervalSince1970: 1_800_000_900)))
        }
        XCTAssertThrowsError(try read(429, ["Retry-After": "120"])) {
            XCTAssertEqual($0 as? SkillUpstreamError, .rateLimited(retryAfter: now.addingTimeInterval(120)))
        }
        XCTAssertThrowsError(try read(403)) { XCTAssertEqual($0 as? SkillUpstreamError, .repositoryUnreachable(status: 403)) }
        XCTAssertThrowsError(try read(404)) { XCTAssertEqual($0 as? SkillUpstreamError, .repositoryUnreachable(status: 404)) }
        XCTAssertThrowsError(try read(422)) { XCTAssertEqual($0 as? SkillUpstreamError, .repositoryUnreachable(status: 422)) }
        XCTAssertThrowsError(try read(502)) { XCTAssertEqual($0 as? SkillUpstreamError, .httpStatus(502)) }
        XCTAssertEqual(
            SkillRepoFetcher.commitsURL(for: SkillRepoRef("acme/one")!)?.absoluteString,
            "https://api.github.com/repos/acme/one/commits/HEAD"
        )
    }

    func testArchiveCommentIsAcceptedOnlyAsACommitID() throws {
        let home = try SkillTestHome()
        for (comment, expected) in [(Self.shaA, Self.shaA as String?), ("not a sha", nil), ("", nil)] {
            var zip = RawZipBuilder()
            zip.entries = [.file("x/SKILL.md", "---\nname: x\n---\n")]
            zip.comment = Data(comment.utf8)
            let url = try zip.write(to: home.url.appendingPathComponent("c-\(UUID().uuidString).zip"))
            XCTAssertEqual(SkillArchiveExtractor.commitID(ofArchiveAt: url), expected)
        }
    }

    // MARK: - Periodic checks

    func testPeriodicCheckIsOffByDefault() throws {
        XCTAssertFalse(AppSettings.default.skillsPeriodicUpdateCheck)
        let legacy = try JSONDecoder().decode(AppSettings.self, from: Data(#"{"displayMode":"remaining"}"#.utf8))
        XCTAssertFalse(legacy.skillsPeriodicUpdateCheck)
        var settings = AppSettings.default
        settings.skillsPeriodicUpdateCheck = true
        let decoded = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(settings))
        XCTAssertTrue(decoded.skillsPeriodicUpdateCheck)
    }

    func testPeriodicCheckerHonoursTheSettingIdlenessAndTheInterval() async {
        let clock = TestClock(Date(timeIntervalSince1970: 1_800_000_000))
        let lastChecked = LockedBox<Date?>(nil)
        let idle = LockedBox(true)
        let checker = SkillPeriodicUpdateChecker(
            check: { lastChecked.value = clock.now },
            lastCheckedAt: { lastChecked.value },
            isIdle: { idle.value },
            now: { clock.now },
            jitter: { 30 * 60 }
        )

        var ran = await checker.tick()
        XCTAssertFalse(ran, "Disabled: never checks")
        await checker.setEnabled(true)
        ran = await checker.tick()
        XCTAssertFalse(ran, "Not even right after being switched on")
        clock.advance(by: 30 * 60)
        idle.value = false
        ran = await checker.tick()
        XCTAssertFalse(ran, "Waits for the Mac to be idle")
        idle.value = true
        ran = await checker.tick()
        XCTAssertTrue(ran)

        clock.advance(by: 24 * 60 * 60)
        ran = await checker.tick()
        XCTAssertFalse(ran, "A day is the minimum; the jitter comes on top")
        clock.advance(by: 30 * 60)
        ran = await checker.tick()
        XCTAssertTrue(ran)
        let started = await checker.checksStarted
        XCTAssertEqual(started, 2)

        await checker.setEnabled(false)
        clock.advance(by: 7 * 24 * 60 * 60)
        ran = await checker.tick()
        XCTAssertFalse(ran)
    }

    func testPolicyClampsJitterAndCountsFromAnyCheck() {
        let last = Date(timeIntervalSince1970: 1_800_000_000)
        let policy = SkillUpdateCheckPolicy(enabled: true, lastCheckedAt: last, jitter: 99 * 60 * 60)
        XCTAssertEqual(policy.jitter, SkillUpdateCheckPolicy.maximumJitter)
        XCTAssertEqual(
            policy.nextDueDate(enabledAt: .distantPast),
            last.addingTimeInterval(SkillUpdateCheckPolicy.minimumInterval + SkillUpdateCheckPolicy.maximumJitter)
        )
        XCTAssertNil(SkillUpdateCheckPolicy(enabled: false, lastCheckedAt: nil, jitter: 0).nextDueDate(enabledAt: last))
    }

    // MARK: - Helpers

    private static func frontmatter(_ name: String) -> String {
        "---\nname: \(name)\n---\n\n# \(name)\n"
    }

    @discardableResult
    private static func installAll(from slug: String, service: SkillsService) async throws -> [Skill] {
        let discovered = await service.discoverSkills(from: [SkillRepoRef(slug)!])
        var installed: [Skill] = []
        for skill in discovered { installed.append(try await service.install(skill, enableFor: [])) }
        await service.clearDiscoveryStaging()
        return installed
    }

    private static func statesByName(_ states: [SkillUpdateState]) throws -> [String: SkillUpdateState] {
        Dictionary(states.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
    }

    private static func stubbedFetcher() -> SkillRepoFetcher {
        let configuration: BoundedDownloader.ConfigurationProvider = {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [UpstreamStubURLProtocol.self]
            return configuration
        }
        return SkillRepoFetcher(
            downloader: BoundedDownloader(configuration: configuration),
            apiConfiguration: configuration
        )
    }
}

extension SkillsService {
    func setClock(_ clock: @escaping @Sendable () -> Date) {
        now = clock
    }
}

private func XCTAssertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    file: StaticString = #filePath,
    line: UInt = #line,
    _ handler: (Error) -> Void
) async {
    do {
        _ = try await expression()
        XCTFail("Expected an error", file: file, line: line)
    } catch {
        handler(error)
    }
}

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date) { current = start }

    var now: Date { lock.withLock { current } }

    func advance(by interval: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(interval) }
    }
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) { stored = value }

    var value: Value {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

/// A repository host in memory: trees, the commit each branch is at, and
/// the failures a test wants. Downloads defer to the real scanner.
final class UpstreamFakeFetcher: SkillRepoFetching, @unchecked Sendable {
    struct Repo {
        var branch: String
        var commit: String?
        var skills: [String: [String: String]]
    }

    private let lock = NSLock()
    private var repos: [String: Repo] = [:]
    private var downloads: [String] = []
    private var lookups = 0
    private var etags: [String] = []
    private var downloadFailure: Error?
    private var commitFailure: Error?
    private var commitFailuresBySlug: [String: Error] = [:]
    private var lookedUp: [String] = []

    var downloadCount: Int { lock.withLock { downloads.count } }
    var downloadedSlugs: [String] { lock.withLock { downloads } }
    var commitLookups: Int { lock.withLock { lookups } }
    /// Every ref the commits API was asked about, as `owner/repo@branch`.
    var lookedUpRefs: [String] { lock.withLock { lookedUp } }

    /// Fails the commit lookup for one repository only.
    func setCommitError(_ error: Error?, for slug: String) {
        lock.withLock { commitFailuresBySlug[slug.lowercased()] = error }
    }
    var etagsSent: [String] { lock.withLock { etags } }
    var downloadError: Error? {
        get { lock.withLock { downloadFailure } }
        set { lock.withLock { downloadFailure = newValue } }
    }
    var commitError: Error? {
        get { lock.withLock { commitFailure } }
        set { lock.withLock { commitFailure = newValue } }
    }

    func setRepo(_ slug: String, branch: String, commit: String?, skills: [String: [String: String]]) {
        lock.withLock { repos[slug] = Repo(branch: branch, commit: commit, skills: skills) }
    }

    func setFile(_ slug: String, path: String, name: String, contents: String) {
        lock.withLock { repos[slug]?.skills[path]?[name] = contents }
    }

    func removeSkill(_ slug: String, path: String) {
        lock.withLock { repos[slug]?.skills[path] = nil }
    }

    func setCommit(_ slug: String, _ commit: String?) {
        lock.withLock { repos[slug]?.commit = commit }
    }

    func downloadRepo(_ ref: SkillRepoRef, into tempDir: URL) async throws -> (root: URL, resolvedBranch: String) {
        let download = try await downloadRevision(ref, into: tempDir)
        return (download.root, download.resolvedBranch)
    }

    func downloadRevision(_ ref: SkillRepoRef, into tempDir: URL) async throws -> SkillRepoDownload {
        let (repo, failure) = lock.withLock { (repos[ref.slug.lowercased()], downloadFailure) }
        if let failure { throw failure }
        guard let repo else {
            throw SkillRepoError.branchNotFound(slug: ref.slug, tried: SkillRepoFetcher.branchCandidates(for: ref))
        }
        lock.withLock { downloads.append(ref.slug) }
        let root = tempDir.appendingPathComponent("\(ref.repo)-\(repo.branch)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for (path, files) in repo.skills {
            let directory = path.split(separator: "/").reduce(root) {
                $0.appendingPathComponent(String($1), isDirectory: true)
            }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for (name, contents) in files {
                try contents.write(to: directory.appendingPathComponent(name), atomically: true, encoding: .utf8)
            }
        }
        return SkillRepoDownload(root: root, resolvedBranch: repo.branch, commit: repo.commit)
    }

    func scanSkills(inRepoRoot root: URL, ref: SkillRepoRef, resolvedBranch: String) throws -> [DiscoveredSkill] {
        try SkillRepoFetcher().scanSkills(inRepoRoot: root, ref: ref, resolvedBranch: resolvedBranch)
    }

    func latestCommit(_ ref: SkillRepoRef, ifNoneMatch etag: String?) async throws -> SkillUpstreamHead? {
        let slug = ref.slug.lowercased()
        let (repo, failure): (Repo?, Error?) = lock.withLock {
            lookups += 1
            lookedUp.append(ref.descriptor)
            if let etag { etags.append(etag) }
            return (repos[slug], commitFailuresBySlug[slug] ?? commitFailure)
        }
        if let failure { throw failure }
        guard let repo else { throw SkillUpstreamError.repositoryUnreachable(status: 404) }
        guard let commit = repo.commit else { return nil }
        // Like GitHub: one ETag per ref, answering for one commit. The
        // default branch keeps the plain tag older tests expect.
        let tag = ref.branch.map { $0 == repo.branch ? "\"etag-\(slug)\"" : "\"etag-\(slug)@\($0)\"" }
            ?? "\"etag-\(slug)\""
        let answered = "\(slug)@\(ref.branch ?? "")"
        if etag == tag, lock.withLock({ lastAnswered[answered] }) == commit { return .notModified }
        lock.withLock { lastAnswered[answered] = commit }
        return .commit(sha: commit, etag: tag)
    }

    private var lastAnswered: [String: String] = [:]
}

/// Answers every request the stubbed `SkillRepoFetcher` makes; records the
/// hosts it was asked for, so a test can prove nothing else was.
final class UpstreamStubURLProtocol: URLProtocol {
    typealias Handler = @Sendable (URLRequest) throws -> (Int, [String: String], Data)
    nonisolated(unsafe) static var handler: Handler?
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seenHosts: [String] = []

    static var hosts: [String] { lock.withLock { seenHosts } }

    static func reset() {
        handler = nil
        lock.withLock { seenHosts = [] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.withLock { Self.seenHosts.append(request.url?.host ?? "") }
        guard let handler = Self.handler, let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (status, headers, body) = try handler(request)
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
