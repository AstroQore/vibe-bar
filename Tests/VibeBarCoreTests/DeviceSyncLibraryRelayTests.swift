import Foundation
import XCTest
@testable import VibeBarCore

private extension SyncStore {
    func discardDecodedLibraryRecords() throws {
        try db().run("UPDATE records SET payload=NULL WHERE collection='library' AND phase=?", [.int(Phase.visible.rawValue)])
    }
}

final class DeviceSyncLibraryRelayTests: XCTestCase {
    func testOldWorkspaceAddsAllCollectionsOnceAndSharesQuotaSessionAndSkill() async throws {
        let fixture = try await makeFixture(collections: ["device", "usage"])
        defer { fixture.relay.kill() }
        let first = fixture.first.engine
        let second = fixture.second.engine
        let originalRoster = await first.context?.pin?.latest
        let original = try XCTUnwrap(originalRoster)
        XCTAssertEqual(Set(original.collections.keys), ["device", "usage"])

        async let upgradeFirst: Void = first.ensureCurrentCollections()
        async let upgradeSecond: Void = second.ensureCurrentCollections()
        _ = try await (upgradeFirst, upgradeSecond)
        try await first.pull()
        try await second.pull()
        let firstRoster = await first.context?.pin?.latest
        let secondRoster = await second.context?.pin?.latest
        let upgraded = try XCTUnwrap(firstRoster)
        XCTAssertEqual(upgraded, secondRoster)
        XCTAssertEqual(upgraded.version, original.version + 1)
        XCTAssertEqual(Set(upgraded.collections.keys), ["device", "usage", "quota", "quota-forecast", "session", "transcript", "request", "library"])
        for name in DeviceSyncEngine.currentCollections {
            XCTAssertEqual(upgraded.collections[name]?.count, 1)
        }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let identity = AccountIdentity(id: "example", tool: .codex, accountId: "portable-example", source: .oauthCLI)
        let quota = AccountQuota(accountId: identity.id, tool: .codex, buckets: [
            .init(id: "window", title: "Example", shortLabel: "Ex", usedPercent: 31)
        ], queriedAt: now)
        try await DeviceSyncQuotaService(engine: first).publish(local: [.init(identity: identity, snapshot: quota)],
                                                                enabled: true, now: now)

        let sessions = DeviceSyncSessionService(engine: first, homeDirectory: fixture.first.home.path)
        let index = try SessionIndexStore(url: fixture.first.home.appendingPathComponent("sessions.sqlite3"))
        _ = try await index.upsertSession(.init(provider: .codex, sessionID: "sample-session",
            title: "Shared session", createdAt: now, lastActiveAt: now,
            sourcePath: fixture.first.home.appendingPathComponent("example.jsonl").path))
        try await sessions.publish(index: index, generation: 1, preferences: .default, now: now)

        let skill = ".agents/skills/example/SKILL.md"
        try write("Shared skill", at: fixture.first.home.appendingPathComponent(skill))
        try await fixture.first.library.refresh(preferences: .init(skills: true))
        try await fixture.second.pullAndRefresh()

        let receivedQuota = try await DeviceSyncQuotaService(engine: second).read(local: [], enabled: true, now: now)
        XCTAssertEqual(receivedQuota.remoteOnly.first?.buckets.first?.usedPercent, 31)
        let receivingSessions = DeviceSyncSessionService(engine: second, homeDirectory: fixture.second.home.path)
        try await receivingSessions.indexRemote(enabled: true)
        let page = try await receivingSessions.query(index: nil, generation: 0, text: "Shared session", now: now)
        XCTAssertEqual(page.rows.map(\.summary.sessionID), ["sample-session"])
        let incoming = try await fixture.second.item(.skill("example"))
        XCTAssertTrue(incoming.needsConfirmation)
        let selection = try XCTUnwrap(incoming.candidates.first?.selection)
        try await fixture.second.library.perform(.confirmInstall(selection))
        let installed = try String(contentsOf: fixture.second.home.appendingPathComponent(skill), encoding: .utf8)
        XCTAssertEqual(installed, "Shared skill")
        let final = await second.context?.pin?.latest?.version
        XCTAssertEqual(final, upgraded.version)
        await first.stop()
        await second.stop()
    }

    func testSkillInstallFastForwardForkDecisionsAndRemovalOnLoopbackRelay() async throws {
        let fixture = try await makeFixture()
        defer { fixture.relay.kill() }
        let name = "example"
        let item = DeviceSyncLibraryItemID.skill(name)
        let a = fixture.first.home.appendingPathComponent(".agents/skills/example")
        let b = fixture.second.home.appendingPathComponent(".agents/skills/example")
        try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
        let shared = Data((0..<(SyncLibraryRecords.chunkSize + 8)).map { UInt8(truncatingIfNeeded: $0) })
        try shared.write(to: a.appendingPathComponent("payload"))
        try Data("seed".utf8).write(to: a.appendingPathComponent("SKILL.md"))
        try await fixture.first.library.refresh()
        try Data("original".utf8).write(to: a.appendingPathComponent("SKILL.md"))
        try await fixture.first.library.refresh()
        try await fixture.second.engine.pull()
        try await fixture.second.engine.store.discardDecodedLibraryRecords()
        try await fixture.second.library.refresh()
        let incoming = try await fixture.second.item(item)
        XCTAssertEqual(incoming.relation, .remoteOnly)
        XCTAssertTrue(incoming.needsConfirmation)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.path))
        let first = try XCTUnwrap(incoming.candidates.first?.selection)
        do {
            try await fixture.second.library.perform(.adopt(first, expectedLocalHash: nil))
            XCTFail("An unconfirmed skill was accepted")
        } catch DeviceSyncLibraryError.confirmationRequired { }
        try await fixture.second.library.perform(.confirmInstall(first))
        try await fixture.second.library.perform(.confirmInstall(first))
        XCTAssertEqual(try Data(contentsOf: b.appendingPathComponent("payload")), shared)
        XCTAssertEqual(try readSkill(b), "original")
        try await fixture.first.engine.pull()
        let follower = await fixture.second.engine.libraryMembership()
        let followerRecords = try await fixture.first.engine.visibleRecords(owner: XCTUnwrap(follower?.owner), collection: "library")
        XCTAssertEqual(followerRecords.first { $0["id"] == .string("skill/example") }?["base"], .null)

        try Data("update".utf8).write(to: a.appendingPathComponent("SKILL.md"))
        try await fixture.first.library.refresh()
        try await fixture.second.pullAndRefresh()
        XCTAssertEqual(try readSkill(b), "update")
        let activity = await fixture.second.library.status.activities.first
        XCTAssertEqual(activity?.automatic, true)
        let backup = try XCTUnwrap(activity?.backupURL)
        XCTAssertEqual(try readSkill(backup.appendingPathComponent("skill")), "original")

        try Data("remote branch".utf8).write(to: a.appendingPathComponent("SKILL.md"))
        try Data("local branch".utf8).write(to: b.appendingPathComponent("SKILL.md"))
        try await fixture.first.library.refresh()
        try await fixture.second.pullAndRefresh()
        let conflict = try await fixture.second.item(item)
        XCTAssertEqual(conflict.relation, .conflict)
        XCTAssertTrue(conflict.unrelatedDeviceIDs.isEmpty)
        XCTAssertEqual(conflict.candidates.first?.files?.modified, ["SKILL.md"])
        let branch = try XCTUnwrap(conflict.candidates.first?.selection)
        try await fixture.second.library.perform(.keepBoth(branch))
        try await fixture.second.library.perform(.keepBoth(branch))
        let duplicate = b.deletingLastPathComponent().appendingPathComponent(name + "-" + branch.hash.prefix(12))
        XCTAssertEqual(try readSkill(duplicate), "remote branch")
        XCTAssertEqual(try readSkill(b), "local branch")
        let kept = try await fixture.second.item(item)
        try await fixture.second.library.perform(.adopt(branch, expectedLocalHash: kept.localHash))
        XCTAssertEqual(try readSkill(b), "remote branch")

        try FileManager.default.removeItem(at: a)
        try await fixture.first.library.refresh()
        try await fixture.second.pullAndRefresh()
        let removed = try await fixture.second.item(item)
        XCTAssertEqual(removed.removedBy, [first.deviceID])
        XCTAssertEqual(try readSkill(b), "remote branch")
        try await fixture.second.library.perform(.acknowledgeRemoval(item, devices: removed.removedBy))
        let acknowledged = try await fixture.second.item(item)
        XCTAssertTrue(acknowledged.removedBy.isEmpty)
        XCTAssertEqual(try readSkill(b), "remote branch")

        try await fixture.first.library.perform(.preferences(.init(skills: false, instructions: true)))
        try await fixture.second.pullAndRefresh()
        let cleared = try await fixture.second.item(item)
        XCTAssertTrue(cleared.removedBy.isEmpty)
        let visible = try await fixture.second.engine.visibleRecords(owner: first.deviceID, collection: "library")
        XCTAssertFalse(visible.contains { $0["id"]?.text?.hasPrefix("skill/") == true })
    }

    func testAcceptingSkillRemovalBacksUpAndPublishesWithoutRemovingAnythingOnThePeer() async throws {
        let fixture = try await makeFixture()
        defer { fixture.relay.kill() }
        let item = DeviceSyncLibraryItemID.skill("example")
        let first = fixture.first
        let second = fixture.second
        let firstDirectory = first.home.appendingPathComponent(".agents/skills/example")
        let secondDirectory = second.home.appendingPathComponent(".agents/skills/example")
        let firstMember = await first.engine.libraryMembership()
        let secondMember = await second.engine.libraryMembership()
        let firstID = try XCTUnwrap(firstMember?.owner)
        let secondID = try XCTUnwrap(secondMember?.owner)
        try await second.library.refresh()
        let skills = await second.library.skills
        let original = try SyncLibraryArchive.encode([.init("SKILL.md", Data("Local copy".utf8))])
        _ = try await skills.applyLibrarySkill("example", content: original, expected: nil,
                                               defaultApps: [.codex], syncMethod: .copy)
        let projection = SkillAppCatalog.skillsDirectory(for: .codex, homeDirectory: second.home.path)
            .appendingPathComponent("example")
        XCTAssertEqual(try readSkill(projection), "Local copy")
        try write("Old peer copy", at: firstDirectory.appendingPathComponent("SKILL.md"))
        try await first.library.refresh()
        try FileManager.default.removeItem(at: firstDirectory)
        try await first.library.refresh()
        try await second.engine.pull()

        // This local copy has never published a head of its own.
        let hash = SyncLibraryArchive.digest(original)
        let remove = DeviceSyncLibraryAction.removeLocal(item, expectedLocalHash: hash, devices: [firstID])
        func assertChanged(_ action: DeviceSyncLibraryAction) async throws {
            do {
                try await second.library.perform(action)
                XCTFail("A stale or ineligible removal was accepted")
            } catch DeviceSyncLibraryError.changed {}
        }
        try await assertChanged(.removeLocal(item, expectedLocalHash: hash, devices: [secondID]))
        try await assertChanged(.removeLocal(item, expectedLocalHash: hash, devices: []))
        try await assertChanged(.removeLocal(item, expectedLocalHash: "stale", devices: [firstID]))
        try await assertChanged(.removeLocal(.instructions, expectedLocalHash: hash, devices: [firstID]))
        let link = secondDirectory.appendingPathComponent("linked")
        let outside = second.home.appendingPathComponent("external")
        try Data("External data".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        try await assertChanged(remove)
        try FileManager.default.removeItem(at: link)
        let skillFile = secondDirectory.appendingPathComponent("SKILL.md")
        try FileManager.default.removeItem(at: skillFile)
        try await assertChanged(remove)
        try write("Local copy", at: skillFile)
        let projectionRoot = projection.deletingLastPathComponent()
        let externalProjections = second.home.appendingPathComponent("external-projections")
        try FileManager.default.moveItem(at: projectionRoot, to: externalProjections)
        try FileManager.default.createSymbolicLink(at: projectionRoot, withDestinationURL: externalProjections)
        do {
            try await second.library.perform(remove)
            XCTFail("A symbolic link above an app projection was accepted")
        } catch DeviceSyncLibraryError.unavailable {}
        XCTAssertEqual(try readSkill(externalProjections.appendingPathComponent("example")), "Local copy")
        try FileManager.default.removeItem(at: projectionRoot)
        try FileManager.default.moveItem(at: externalProjections, to: projectionRoot)
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "External data")
        XCTAssertEqual(try readSkill(secondDirectory), "Local copy")

        try await second.library.perform(remove)
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondDirectory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: projection.path))
        let secondStatus = await second.library.status
        XCTAssertEqual(secondStatus.attentionCount, 0)
        try await assertChanged(remove)
        try await first.pullAndRefresh()
        let firstStatus = await first.library.status
        XCTAssertEqual(firstStatus.attentionCount, 0)
        XCTAssertTrue(firstStatus.scopes[.skills]?.items.isEmpty == true)
        let acknowledged = await first.library.journal.acknowledgedRemovals?[item]
        XCTAssertEqual(acknowledged, [secondID])
        let records = try await first.engine.visibleRecords(owner: secondID, collection: SyncLibraryRecords.collection)
        XCTAssertTrue(SyncLibraryRecords(records).removed.contains("example"))

        let backup = try XCTUnwrap(skills.listBackups().first { $0.skill?.directory == "example" })
        XCTAssertEqual(try readSkill(backup.url.appendingPathComponent("skill")), "Local copy")
        _ = try await skills.restoreBackup(backup.url)
        XCTAssertEqual(try readSkill(secondDirectory), "Local copy")
    }

    func testIndependentSkillHistoriesIdentifyThePeerWithoutACommonAncestor() async throws {
        let fixture = try await makeFixture()
        defer { fixture.relay.kill() }
        let first = fixture.first
        let second = fixture.second
        let item = DeviceSyncLibraryItemID.skill("example")
        let firstFile = first.home.appendingPathComponent(".agents/skills/example/SKILL.md")
        let secondFile = second.home.appendingPathComponent(".agents/skills/example/SKILL.md")
        try write("Unchanged local copy", at: firstFile)
        try await first.library.refresh()
        for revision in 0...8 {
            try write("Independent revision \(revision)", at: secondFile)
            try await second.library.refresh()
        }
        try await first.pullAndRefresh()
        let conflict = try await first.item(item)
        XCTAssertEqual(conflict.relation, .conflict)
        XCTAssertEqual(conflict.unrelatedDeviceIDs, Set(conflict.candidates.map(\.selection.deviceID)))
        XCTAssertEqual(conflict.unrelatedDeviceIDs.count, 1)
        XCTAssertEqual(try String(contentsOf: firstFile, encoding: .utf8), "Unchanged local copy")
    }

    func testInstructionMergeConflictAndSettingsUndoOnLoopbackRelay() async throws {
        let fixture = try await makeFixture()
        defer { fixture.relay.kill() }
        let firstFile = fixture.first.home.appendingPathComponent(".agents/AGENTS.md")
        let secondFile = fixture.second.home.appendingPathComponent(".agents/AGENTS.md")
        let base = "# A\nbase a\n# B\nbase b\n"
        let privateBlock = "<!-- vibebar:local-only -->\nprivate\n<!-- /vibebar:local-only -->\n"
        try write(base, at: firstFile)
        try write("# A\nbase a\n" + privateBlock + "# B\nbase b\n", at: secondFile)
        try await fixture.first.library.refresh()
        try await fixture.second.pullAndRefresh()
        try await fixture.first.pullAndRefresh()
        let equal = try await fixture.second.item(.instructions)
        XCTAssertEqual(equal.relation, .same)
        let peer = try XCTUnwrap(equal.candidates.first?.selection.deviceID)
        let published = try await fixture.first.engine.visibleRecords(
            owner: await fixture.second.engine.libraryMembership()!.owner, collection: "library"
        )
        let text = try XCTUnwrap(SyncLibraryRecords(published).values[.instructions]?.content)
        XCTAssertEqual(String(decoding: text, as: UTF8.self), base)

        let remote = "# A\nremote a\n# B\nbase b\n"
        let local = "# A\nbase a\n" + privateBlock + "# B\nlocal b\n"
        try write(remote, at: firstFile)
        try write(local, at: secondFile)
        try await fixture.first.library.refresh()
        try await fixture.second.pullAndRefresh()
        let merged = "# A\nremote a\n" + privateBlock + "# B\nlocal b\n"
        XCTAssertEqual(try String(contentsOf: secondFile, encoding: .utf8), merged)
        let mergeActivity = await fixture.second.library.status.activities.first
        XCTAssertEqual(mergeActivity?.action, .merge)
        let mergeBackup = try XCTUnwrap(mergeActivity?.backupURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mergeBackup.path))
        try await fixture.first.pullAndRefresh()
        XCTAssertEqual(try String(contentsOf: firstFile, encoding: .utf8), "# A\nremote a\n# B\nlocal b\n")

        try write("# A\nremote conflict\n# B\nremote b conflict\n", at: firstFile)
        try write("# A\nlocal conflict\n" + privateBlock + "# B\nlocal b conflict\n", at: secondFile)
        try await fixture.first.library.refresh()
        try await fixture.second.pullAndRefresh()
        let conflict = try await fixture.second.item(.instructions)
        XCTAssertEqual(conflict.relation, .conflict)
        let candidate = try XCTUnwrap(conflict.candidates.first)
        let firstSection = try XCTUnwrap(candidate.sections.first)
        let secondSection = try XCTUnwrap(candidate.sections.last)
        XCTAssertEqual(candidate.sections.count, 2)
        XCTAssertEqual(firstSection.title, "A")
        XCTAssertEqual(secondSection.title, "B")
        try await fixture.second.library.perform(.resolveInstructions(candidate.selection, expectedLocalHash: conflict.localHash,
                                                                      choices: [firstSection.id: .remote]))
        XCTAssertEqual(try String(contentsOf: secondFile, encoding: .utf8),
                       "# A\nlocal conflict\n" + privateBlock + "# B\nlocal b conflict\n")
        await fixture.second.library.suspend()
        try await fixture.second.library.refresh()
        let resumed = try await fixture.second.item(.instructions)
        XCTAssertEqual(resumed.candidates.first?.sectionChoices, [firstSection.id: .remote])
        try await fixture.second.library.perform(.resolveInstructions(candidate.selection, expectedLocalHash: conflict.localHash,
                                                                      choices: [secondSection.id: .local]))
        XCTAssertEqual(try String(contentsOf: secondFile, encoding: .utf8),
                       "# A\nremote conflict\n" + privateBlock + "# B\nlocal b conflict\n")

        let firstSettings = fixture.first.home.appendingPathComponent(".vibebar/settings.json")
        let secondSettings = fixture.second.home.appendingPathComponent(".vibebar/settings.json")
        try write(#"{"language":"system","mockEnabled":true}"#, at: firstSettings)
        try write(#"{"language":"system","mockEnabled":false,"future":7}"#, at: secondSettings)
        try await fixture.first.library.perform(.preferences(.init(skills: true, instructions: true, settings: true)))
        try await fixture.second.library.perform(.preferences(.init(skills: true, instructions: true, settings: true)))
        try await fixture.second.pullAndRefresh()
        try write(#"{"language":"en","mockEnabled":true}"#, at: firstSettings)
        try await fixture.first.library.refresh()
        try await fixture.second.pullAndRefresh()
        XCTAssertEqual(SettingsDocument.read(from: secondSettings)?["language"] as? String, "en")
        XCTAssertEqual(SettingsDocument.read(from: secondSettings)?["mockEnabled"] as? Bool, false)
        XCTAssertEqual(SettingsDocument.read(from: secondSettings)?["future"] as? Int, 7)
        let applied = await fixture.second.library.status.activities.first
        XCTAssertEqual(applied?.item, .setting(.language))
        let appliedID = try XCTUnwrap(applied?.id)
        try await fixture.second.library.perform(.undo(appliedID))
        try await fixture.second.library.perform(.undo(appliedID))
        try await fixture.second.pullAndRefresh()
        XCTAssertEqual(SettingsDocument.read(from: secondSettings)?["language"] as? String, "system")

        try await fixture.first.library.perform(.preferences(.init(skills: false, instructions: false, settings: false)))
        try await fixture.second.pullAndRefresh()
        let visible = try await fixture.second.engine.visibleRecords(owner: peer, collection: "library")
        XCTAssertTrue(visible.isEmpty)
    }

    func testPreparedSkillApplicationResumesAndUnchangedRefreshDoesNotPublish() async throws {
        let fixture = try await makeFixture()
        defer { fixture.relay.kill() }
        try await fixture.second.library.refresh()
        let member = await fixture.second.engine.libraryMembership()
        let workspace = try XCTUnwrap(member?.workspace)
        let content = try SyncLibraryArchive.encode([.init("SKILL.md", Data("recovered".utf8))])
        let hash = SyncLibraryArchive.digest(content)
        let activity = DeviceSyncLibraryActivity(time: Date(), sourceDeviceID: "example-peer", item: .skill("recovered"),
                                                  action: .install)
        let receipt = SyncLibraryJournal.Receipt(activity: activity, previousHash: nil, resultHash: hash,
            previousSetting: nil, resultSettingContentHash: nil, previousInstructionRevision: nil,
            resultInstructionHash: nil, sourceHash: hash)
        var journal = SyncLibraryJournal()
        journal.confirmed.insert("recovered")
        journal.pending = .init(receipt: receipt, content: content, base: nil, undo: false)
        let data = try JSONEncoder().encode(journal)
        try await fixture.second.engine.writeLibraryMetadata(data, key: "journal-v1", workspace: workspace)
        await fixture.second.library.suspend()

        try await fixture.second.library.refresh()
        let location = fixture.second.home.appendingPathComponent(".agents/skills/recovered")
        XCTAssertEqual(try readSkill(location), "recovered")
        let activities = await fixture.second.library.status.activities
        XCTAssertEqual(activities.map(\.id), [activity.id])
        let scope = SyncScope(workspace: workspace, collection: "library", owner: try XCTUnwrap(member?.owner))
        let head = try await fixture.second.engine.store.head(scope, phase: .writer)?.number
        try await fixture.second.library.refresh()
        let last = try await fixture.second.engine.store.head(scope, phase: .writer)?.number
        XCTAssertEqual(last, head)
    }

    func testHostilePeerPayloadIsIgnoredBeforeAnySkillWrite() async throws {
        let fixture = try await makeFixture()
        defer { fixture.relay.kill() }
        let hostile = Data([0, 0, 0, 1, 0xFF, 1, 0, 0, 0, 0])
        let records = SyncLibraryRecords.skill("skill/example", SyncLibraryValue(hostile))
        let invalid = records.map { SyncMutation(identifier: $0.key, payload: $0.value) }
        let marker = SyncLibraryRecords.record("skill/../escape", kind: "skill", fields: ["removed": .bool(true)])
        try await fixture.first.engine.submit(collection: "library",
            changes: invalid + [SyncMutation(identifier: "skill/../escape", payload: marker)])
        try await fixture.second.pullAndRefresh()
        let status = await fixture.second.library.status
        XCTAssertTrue(status.scopes[.skills]?.items.isEmpty == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.second.home.appendingPathComponent(".agents").path))
    }

    func testKeepLocalResolvesSkillsInstructionsAndSettingsOnTheOtherDevice() async throws {
        let fixture = try await makeFixture()
        defer { fixture.relay.kill() }
        try await seedFork(fixture.first, fixture.second)
        let before = await fixture.first.library.status
        XCTAssertEqual(before.attentionCount, 3)
        XCTAssertEqual(before.attentionItems.map(\.problem), [.conflict, .conflict, .conflict])
        let skill = try XCTUnwrap(before.attentionItems.first)
        XCTAssertEqual(skill.candidates.first?.files?.modified, ["SKILL.md"])
        XCTAssertNotNil(skill.localModifiedAt)
        XCTAssertNotNil(skill.candidates.first?.modifiedAt)
        let instructions = before.attentionItems.first { $0.category == .instructions }
        XCTAssertEqual(instructions?.candidates.first?.sections.map(\.title), ["Rules"])
        let setting = before.attentionItems.first { $0.category == .settings }
        XCTAssertEqual(setting?.candidates.first?.setting?.local?.identifier, "en")
        XCTAssertEqual(setting?.candidates.first?.setting?.remote.identifier, "zh-Hans")

        for row in before.attentionItems {
            guard let choice = row.actions.first, case let .library(action) = choice else {
                return XCTFail("Missing keep-local action")
            }
            try await fixture.first.library.perform(action)
        }
        let resolved = await fixture.first.library.status
        XCTAssertEqual(resolved.attentionCount, 0)
        try await fixture.second.pullAndRefresh()
        try assertForkContents(fixture.second, skill: "First", instructions: "First", language: "en")
        let followed = await fixture.second.library.status
        XCTAssertEqual(followed.attentionCount, 0)
        for item in forkItems {
            let first = try await fixture.first.item(item)
            let second = try await fixture.second.item(item)
            XCTAssertEqual(first.localHash, second.localHash)
        }
        try await fixture.first.pullAndRefresh()
        XCTAssertEqual(try readSkill(fixture.first.home.appendingPathComponent(".agents/skills/fork")), "First")

        let settings = SyncLibrarySettings(homeDirectory: fixture.first.home.path)
        let actual = Data("actual".utf8)
        try settings.apply(.menuBarColorBasis, content: Data("forecast".utf8), expected: SyncLibraryArchive.digest(actual))
        try await fixture.first.library.refresh()
        try await fixture.second.pullAndRefresh()
        let follower = try SyncLibrarySettings(homeDirectory: fixture.second.home.path).read()
        XCTAssertEqual(follower[.menuBarColorBasis], Data("forecast".utf8))
    }

    func testAdoptPublishesSameResolutionAndChangesOnlyTheSelectedContent() async throws {
        let fixture = try await makeFixture()
        defer { fixture.relay.kill() }
        try await seedFork(fixture.first, fixture.second)
        for item in forkItems {
            let row = try await fixture.first.item(item)
            let selection = try XCTUnwrap(row.candidates.first?.selection)
            try await fixture.first.library.perform(.adopt(selection, expectedLocalHash: row.localHash))
        }
        try await fixture.second.pullAndRefresh()
        for peer in [fixture.first, fixture.second] {
            try assertForkContents(peer, skill: "Second", instructions: "Second", language: "zh-Hans")
            let status = await peer.library.status
            XCTAssertEqual(status.attentionCount, 0)
        }
        for item in forkItems {
            let first = try await fixture.first.item(item)
            let second = try await fixture.second.item(item)
            XCTAssertEqual(first.localHash, second.localHash)
        }
    }

    func testOppositeConcurrentDecisionsConvergeByRevisionWithoutFlipping() async throws {
        let fixture = try await makeFixture()
        defer { fixture.relay.kill() }
        try await seedFork(fixture.first, fixture.second)
        var winners: [DeviceSyncLibraryItemID: String] = [:]
        for item in forkItems {
            // Each device still has the pre-decision peer head locally.
            for peer in [fixture.first, fixture.second] {
                let row = try await peer.item(item)
                try await peer.library.perform(.keepLocal(item, expectedHash: row.localHash,
                                                          remoteHashes: Set(row.candidates.map(\.selection.hash))))
            }
            let first = try await fixture.first.item(item)
            let second = try await fixture.second.item(item)
            let left = try XCTUnwrap(first.localHash)
            let right = try XCTUnwrap(second.localHash)
            XCTAssertNotEqual(left, right)
            winners[item] = max(left, right)
        }
        for peer in [fixture.second, fixture.first, fixture.second, fixture.first] {
            try await peer.pullAndRefresh()
            let status = await peer.library.status
            XCTAssertEqual(status.attentionCount, 0)
            for item in forkItems {
                let row = try await peer.item(item)
                XCTAssertEqual(row.localHash, winners[item])
            }
        }
    }

    func testMatchingLegacyKeepLocalDecisionIsPublishedOnUpgrade() async throws {
        let fixture = try await makeFixture()
        defer { fixture.relay.kill() }
        try await seedFork(fixture.first, fixture.second)
        let peer = fixture.first
        let item = DeviceSyncLibraryItemID.setting(.language)
        let conflict = try await peer.item(item)
        let membership = await peer.engine.libraryMembership()
        let workspace = try XCTUnwrap(membership?.workspace)
        let data = try await peer.engine.libraryMetadata("journal-v1", workspace: workspace)
        var journal = try JSONDecoder().decode(SyncLibraryJournal.self, from: XCTUnwrap(data))
        journal.dismissed[item] = .init(local: SyncLibraryArchive.digest(Data("en".utf8)),
                                       remotes: Set(conflict.candidates.map(\.selection.hash)))
        try await peer.engine.writeLibraryMetadata(JSONEncoder().encode(journal), key: "journal-v1", workspace: workspace)
        await peer.library.suspend()
        try await peer.library.refresh()
        try await fixture.second.pullAndRefresh()
        let after = try await fixture.second.item(item)
        XCTAssertFalse(after.isPending)
        let remote = try SyncLibrarySettings(homeDirectory: fixture.second.home.path).read()[.language]
        XCTAssertEqual(remote, Data("en".utf8))
    }

    private var forkItems: [DeviceSyncLibraryItemID] { [.skill("fork"), .instructions, .setting(.language)] }

    private func seedFork(_ first: Peer, _ second: Peer) async throws {
        let preferences = DeviceSyncLibraryPreferences(skills: true, instructions: true, settings: true)
        for (peer, marker, language) in [(first, "First", "en"), (second, "Second", "zh-Hans")] {
            try write("Base", at: peer.home.appendingPathComponent(".agents/skills/fork/SKILL.md"))
            try write("# Rules\nBase\n", at: peer.home.appendingPathComponent(".agents/AGENTS.md"))
            try write(#"{"language":"system","menuBarColorBasis":"actual"}"#, at: peer.home.appendingPathComponent(".vibebar/settings.json"))
            try await peer.library.refresh(preferences: preferences)
            try write(marker, at: peer.home.appendingPathComponent(".agents/skills/fork/SKILL.md"))
            try write("# Rules\n" + marker + "\n", at: peer.home.appendingPathComponent(".agents/AGENTS.md"))
            try write(#"{"language":""# + language + #"","menuBarColorBasis":"actual"}"#,
                      at: peer.home.appendingPathComponent(".vibebar/settings.json"))
            try await peer.library.refresh()
        }
        try await first.pullAndRefresh()
        try await second.pullAndRefresh()
        for peer in [first, second] {
            let status = await peer.library.status
            XCTAssertEqual(status.attentionCount, 3)
        }
    }

    private func assertForkContents(_ peer: Peer, skill: String, instructions: String, language: String) throws {
        XCTAssertEqual(try readSkill(peer.home.appendingPathComponent(".agents/skills/fork")), skill)
        XCTAssertEqual(try String(contentsOf: peer.home.appendingPathComponent(".agents/AGENTS.md"), encoding: .utf8),
                       "# Rules\n" + instructions + "\n")
        let settings = try SyncLibrarySettings(homeDirectory: peer.home.path).read()
        XCTAssertEqual(settings[.language], Data(language.utf8))
        XCTAssertEqual(settings[.menuBarColorBasis], Data("actual".utf8))
    }

    private struct Peer {
        let home: URL
        let engine: DeviceSyncEngine
        let library: DeviceSyncLibraryService

        func pullAndRefresh() async throws {
            try await engine.pull()
            try await library.refresh()
        }

        func item(_ item: DeviceSyncLibraryItemID) async throws -> DeviceSyncLibraryItem {
            let status = await library.status
            return try XCTUnwrap(status.scopes[item.scope]?.items.first { $0.id == item })
        }
    }

    private func makeFixture(collections: Set<String> = ["device", "usage", "library"]) async throws -> (relay: LocalDeviceSyncRelay, first: Peer, second: Peer) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let relay = try LocalDeviceSyncRelay(root: root)
        try relay.start()
        func peer(_ name: String) -> Peer {
            let home = root.appendingPathComponent(name, isDirectory: true)
            let engine = DeviceSyncEngine(store: SyncStore(homeDirectory: home.path),
                vault: SyncIdentityStore(backend: DeviceSyncTestVault().backend), allowLoopback: true, attempts: 1)
            let service = DeviceSyncLibraryService(engine: engine, homeDirectory: home.path,
                preferences: .init(skills: true, instructions: true), ensureCollections: { _ in
                throw DeviceSyncLibraryError.unavailable
            })
            return Peer(home: home, engine: engine, library: service)
        }
        let first = peer("first")
        let second = peer("second")
        let draft = try await first.engine.prepareBootstrap()
        let credential = try await relay.provision(draft)
        try await first.engine.bootstrap(draft, credential: credential, origin: relay.origin, recoverySaved: true,
                                         collections: collections)
        let code = try await first.engine.announcePairing()
        let check = try await second.engine.join(code: code, name: "Second")
        _ = try await first.engine.approvePairing(code: code, matchingCheck: check)
        try await second.engine.completeJoin()
        for peer in [first, second] {
            try await peer.engine.sendHeartbeat(.object(["name": .string("Example"), "platform": .string("macos"),
                "app_version": .string("0"), "time_zone": .string("UTC"), "sources": .object([:]), "sleep": .bool(false)]))
        }
        try await first.engine.pull()
        try await second.engine.pull()
        return (relay, first, second)
    }

    private func write(_ contents: String, at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url, options: .atomic)
    }

    private func readSkill(_ directory: URL) throws -> String {
        try String(contentsOf: directory.appendingPathComponent("SKILL.md"), encoding: .utf8)
    }
}
