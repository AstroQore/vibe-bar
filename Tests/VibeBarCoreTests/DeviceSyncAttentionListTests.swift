import XCTest
@testable import VibeBarCore

final class DeviceSyncAttentionListTests: XCTestCase {
    private let modified = Date(timeIntervalSince1970: 1_900_000_000)
    private let names = ["peer": "Office", "other": "Studio"]

    private func member() -> DeviceSyncPresentation {
        let details = [
            SyncDeviceInfo(id: "local", name: "Laptop", platform: "macos", version: "1.0", at: 1_900_000_000, isLocal: true, state: .current),
            SyncDeviceInfo(id: "peer", name: "Office", platform: "macos", version: "1.0", at: 1_900_000_000, isLocal: false, state: .current),
        ]
        return DeviceSyncPresentation(status: SyncDeviceSnapshot(local: .current, details: details))
    }

    private func candidate(_ item: DeviceSyncLibraryItemID, device: String = "peer", files: DeviceSyncLibraryFileDiff? = nil,
                           sections: [DeviceSyncLibrarySectionConflict] = [],
                           setting: DeviceSyncLibrarySettingDiff? = nil) -> DeviceSyncLibraryCandidate {
        DeviceSyncLibraryCandidate(selection: .init(item: item, deviceID: device, hash: "r-" + device), isLeading: true,
                                   files: files, sections: sections, setting: setting, modifiedAt: modified)
    }

    /// A library status as a preview controller hands it to the model.
    private func previewStatus() async throws -> DeviceSyncLibraryStatus {
        let conflict = DeviceSyncLibraryItemID.skill("review")
        let offered = DeviceSyncLibraryItemID.skill("offered")
        let density = DeviceSyncLibraryItemID.setting(.popoverDensity)
        let skills = DeviceSyncLibraryScopeStatus(enabled: true, items: [
            .init(id: .skill("linked"), relation: .conflict, notice: .symbolicLink(path: "scripts/run")),
            .init(id: conflict, relation: .conflict, localHash: "l",
                  candidates: [candidate(conflict, files: .init(added: ["a.md"], removed: ["b.md"], modified: ["SKILL.md"]))],
                  localModifiedAt: modified, unrelatedDeviceIDs: ["peer"]),
            .init(id: offered, relation: .remoteOnly, candidates: [candidate(offered), candidate(offered, device: "other")],
                  needsConfirmation: true),
            .init(id: .skill("gone"), relation: .localOnly, localHash: "l", removedBy: ["peer"]),
            .init(id: .skill("absent"), relation: .same, removedBy: ["peer"]),
        ])
        let instructions = DeviceSyncLibraryScopeStatus(enabled: true, items: [
            .init(id: .instructions, relation: .conflict, localHash: "l", candidates: [candidate(.instructions, sections: [
                .init(id: "1", title: "## Setup", ancestor: nil, local: "mine", remote: "theirs"),
                .init(id: "2", title: nil, ancestor: nil, local: "x", remote: "y"),
            ])], localModifiedAt: modified),
        ])
        let settings = DeviceSyncLibraryScopeStatus(enabled: true, items: [
            .init(id: density, relation: .conflict, localHash: "l", candidates: [
                candidate(density, setting: .init(local: .popoverDensity(.compact), remote: .popoverDensity(.spacious))),
            ]),
        ])
        let preview = DeviceSyncLibraryPreview(status: .init(
            scopes: [.skills: skills, .instructions: instructions, .settings: settings], localDeviceID: "local"))
        for await status in await preview.statuses() { return status }
        throw XCTSkip("the preview yielded nothing")
    }

    func testGroupsCoverEveryPendingItemOnce() async throws {
        var presentation = member()
        presentation.updateLibrary(try await previewStatus())
        let groups = DeviceSyncAttentionGroup.groups(presentation.attentionItems, names: names)
        XCTAssertEqual(groups.map(\.range), [.skills, .instructions, .settings])
        XCTAssertEqual(groups.map(\.rows.count).reduce(0, +), presentation.attentionCount,
                       "the list holds exactly what the badge counts")
        let ids = groups.flatMap(\.rows).map(\.id)
        XCTAssertFalse(ids.contains { $0.contains("linked") }, "a symbolic-link notice is not pending")
        XCTAssertFalse(ids.contains { $0.contains("absent") }, "a removal without a local copy is not pending")
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertTrue(DeviceSyncAttentionGroup.groups([], names: names).isEmpty, "nothing pending, no list")
    }

    func testRowsNameDevicesAndShowBothSides() async throws {
        var presentation = member()
        presentation.updateLibrary(try await previewStatus())
        let rows = DeviceSyncAttentionGroup.groups(presentation.attentionItems, names: names).flatMap(\.rows)
        func row(_ id: String) throws -> DeviceSyncAttentionRow { try XCTUnwrap(rows.first { $0.id == id }) }

        let setting = try row("library/settings/popoverDensity/conflict")
        XCTAssertEqual(setting.place, .setting(.popoverDensity))
        XCTAssertEqual(setting.values, [L10n.Settings.DeviceSync.Attention.values(
            local: PopoverDensity.compact.label, device: "Office", remote: PopoverDensity.spacious.label)])
        XCTAssertEqual(setting.problem, L10n.Settings.DeviceSync.Attention.Problem.conflict(devices: "Office"))
        XCTAssertTrue(setting.versions.isEmpty, "a setting shows values, not versions")

        let skill = try row("library/skill/review/conflict")
        XCTAssertEqual(skill.place, .skill("review"))
        XCTAssertEqual(skill.versions.map(\.device), [L10n.Settings.DeviceSync.thisMac, "Office"])
        let theirs = try XCTUnwrap(skill.versions.last?.detail)
        let counts = [L10n.Settings.DeviceSync.Library.Files.different(count: 1),
                      L10n.Settings.DeviceSync.Library.Files.notOnThisMac(count: 1),
                      L10n.Settings.DeviceSync.Library.Files.onlyOnThisMac(count: 1)]
        XCTAssertTrue(theirs.contains(L10n.Settings.DeviceSync.Library.Files.relativeToThisMac(
            summary: counts.joined(separator: L10n.Settings.DeviceSync.Library.Files.separator))), theirs)
        XCTAssertEqual(skill.problem, L10n.Settings.DeviceSync.Attention.Problem.neverMatched(devices: "Office"))
        XCTAssertTrue(skill.choices.allSatisfy { !$0.isProminent }, "a conflict has no default side")
        XCTAssertTrue(skill.choices.contains { $0.title == DeviceSyncLibraryChoice.keepMine.title })
        XCTAssertEqual(skill.libraryItem, .skill("review"))

        let offered = try row("library/skill/offered/new")
        XCTAssertEqual(Set(offered.devices), ["Office", "Studio"])
        XCTAssertTrue(offered.choices.contains {
            $0.title == L10n.Settings.DeviceSync.Attention.choiceFrom(choice: DeviceSyncLibraryChoice.install.title, device: "Studio")
        }, "two offers say which device each takes")
        XCTAssertEqual(offered.choices.first?.isProminent, true)

        let removed = try row("library/skill/gone/removed")
        XCTAssertEqual(removed.choices.map(\.title), [DeviceSyncLibraryChoice.removeLocal.title,
            DeviceSyncLibraryChoice.keepLocalCopy.title, DeviceSyncLibraryChoice.stopSyncing.title])
        XCTAssertEqual(removed.choices.map(\.action), [
            .library(.removeLocal(.skill("gone"), expectedLocalHash: "l", devices: ["peer"])),
            .library(.acknowledgeRemoval(.skill("gone"), devices: ["peer"])),
            .library(.excludeSkill("gone", true)),
        ])
        XCTAssertEqual(removed.choices.map(\.isProminent), [true, false, false])

        let instructions = try row("library/instructions/conflict")
        XCTAssertEqual(instructions.place, .instructions)
        XCTAssertEqual(instructions.sections, L10n.Settings.DeviceSync.Attention.sections(titles: DeviceSyncAttentionRow.list(
            ["## Setup", L10n.Settings.DeviceSync.Library.Instructions.untitled])))
        XCTAssertTrue(instructions.choices.contains {
            if case .reviewInstructions = $0.action { $0.title == L10n.Settings.DeviceSync.Library.Instructions.resolve } else { false }
        })
    }

    func testExistingAttentionRowFollowsLanguageChanges() throws {
        let saved = AppLocalization.languageOverride
        defer { AppLocalization.languageOverride = saved }
        AppLocalization.languageOverride = .english
        var presentation = member()
        presentation.ranges[.sessions] = .init(enabled: true, lastError: .storage)
        let row = try XCTUnwrap(DeviceSyncAttentionGroup.groups(presentation.attentionItems, names: [:]).first?.rows.first)
        let english = row.problem
        let action = row.choices.first?.title
        AppLocalization.languageOverride = .simplifiedChinese
        XCTAssertNotEqual(english, row.problem)
        XCTAssertNotEqual(action, row.choices.first?.title)
        XCTAssertEqual(row.problem, DeviceSyncFailure.storage.backgroundMessage)
    }

    func testRangeErrorsAndUnnamedDevices() {
        var presentation = member()
        presentation.ranges[.sessions] = .init(enabled: true, lastError: .storage)
        let item = DeviceSyncLibraryItemID.skill("x")
        presentation.updateLibrary(.init(scopes: [.skills: .init(enabled: true, items: [
            .init(id: item, relation: .remoteAhead, localHash: "l", candidates: [candidate(item, device: "abcd1234")],
                  needsUpdateDecision: true),
        ])]))
        let groups = DeviceSyncAttentionGroup.groups(presentation.attentionItems, names: [:])
        let failure = groups.first?.rows.first
        XCTAssertEqual(failure?.place, .range(.sessions))
        XCTAssertEqual(failure?.problem, DeviceSyncFailure.storage.backgroundMessage)
        XCTAssertEqual(failure?.choices.map(\.action), [.retrySync])
        let update = groups.last?.rows.first
        XCTAssertEqual(update?.devices, [L10n.Settings.DeviceSync.unnamedDevice(id: "ABCD")])
    }

    func testNoticeExplainsTheLink() {
        XCTAssertEqual(DeviceSyncLibraryNotice.symbolicLink(path: "scripts/run").explanation,
                       L10n.Settings.DeviceSync.Library.Notice.symbolicLink(path: "scripts/run"))
        XCTAssertNil(DeviceSyncLibraryNotice.linkedSource.explanation)
    }

    func testMixedConflictHistoriesUseNeutralWording() {
        let row = DeviceSyncAttentionRow(.init(id: "mixed", destination: .library(.skill("review")),
            problem: .conflict, deviceIDs: ["peer", "other"], unrelatedDeviceIDs: ["other"]), names: names)
        XCTAssertEqual(row.problem, L10n.Settings.DeviceSync.Attention.Problem.differentCopies(
            devices: DeviceSyncAttentionRow.list(["Office", "Studio"])))
    }
}
