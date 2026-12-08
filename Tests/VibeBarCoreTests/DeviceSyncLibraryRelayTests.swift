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
        XCTAssertEqual(conflict.candidates.first?.files?.modified, ["SKILL.md"])
        let branch = try XCTUnwrap(conflict.candidates.first?.selection)
        try await fixture.second.library.perform(.keepLocal(item, expectedHash: conflict.localHash, remoteHashes: [branch.hash]))
        let kept = try await fixture.second.item(item)
        XCTAssertTrue(kept.dismissed)
        XCTAssertEqual(try readSkill(b), "local branch")
        try await fixture.second.library.perform(.keepBoth(branch))
        try await fixture.second.library.perform(.keepBoth(branch))
        let duplicate = b.deletingLastPathComponent().appendingPathComponent(name + "-" + branch.hash.prefix(12))
        XCTAssertEqual(try readSkill(duplicate), "remote branch")
        XCTAssertEqual(try readSkill(b), "local branch")
        try await fixture.second.library.perform(.adopt(branch, expectedLocalHash: conflict.localHash))
        XCTAssertEqual(try readSkill(b), "remote branch")

        try FileManager.default.removeItem(at: a)
        try await fixture.first.library.refresh()
        try await fixture.second.pullAndRefresh()
        let removed = try await fixture.second.item(item)
        XCTAssertEqual(removed.removedBy, [first.deviceID])
        XCTAssertEqual(try readSkill(b), "remote branch")

        try await fixture.first.library.perform(.preferences(.init(skills: false, instructions: true)))
        try await fixture.second.pullAndRefresh()
        let cleared = try await fixture.second.item(item)
        XCTAssertTrue(cleared.removedBy.isEmpty)
        let visible = try await fixture.second.engine.visibleRecords(owner: first.deviceID, collection: "library")
        XCTAssertFalse(visible.contains { $0["id"]?.text?.hasPrefix("skill/") == true })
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
