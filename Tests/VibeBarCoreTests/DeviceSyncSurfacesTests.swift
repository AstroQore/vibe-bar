import XCTest
@testable import VibeBarCore

final class DeviceSyncSurfacesTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_900_000_000)

    private func info(_ id: String, _ name: String?, local: Bool = false, _ state: SyncDeviceState = .current) -> SyncDeviceInfo {
        SyncDeviceInfo(id: id, name: name, platform: "macos", version: "1.0", at: 1_900_000_000, isLocal: local, state: state)
    }

    private func member(_ local: SyncDeviceState = .current) -> DeviceSyncPresentation {
        let details = [info("local", "Studio", local: true, local), info("peer", "Office")]
        return DeviceSyncPresentation(status: SyncDeviceSnapshot(local: local, details: details))
    }

    // MARK: What syncs

    func testRangeStatePrecedence() {
        func state(_ status: DeviceSyncRangeStatus, syncing: Bool = false) -> DeviceSyncRangeState {
            DeviceSyncRangeState(status, isSyncing: syncing)
        }
        XCTAssertEqual(state(.init(enabled: false, pendingCount: 3, lastError: .storage)), .off)
        XCTAssertEqual(state(.init(enabled: true, pendingCount: 3, lastError: .storage)), .failed(.storage))
        XCTAssertEqual(state(.init(enabled: true, pendingCount: 3, hasPendingPublication: true)), .needsAttention(3))
        XCTAssertEqual(state(.init(enabled: true, hasPendingPublication: true)), .waiting)
        XCTAssertEqual(state(.init(enabled: true, hasPendingPublication: true), syncing: true), .sending)
        XCTAssertEqual(state(.init(enabled: true)), .notYet)
        XCTAssertEqual(state(.init(enabled: true, lastReceivedAt: now)), .upToDate)

        XCTAssertEqual(DeviceSyncRangeState.upToDate.tone, .good)
        XCTAssertEqual(DeviceSyncRangeState.waiting.tone, .active)
        XCTAssertEqual(DeviceSyncRangeState.failed(.relayUnavailable).tone, .attention)
        XCTAssertEqual(DeviceSyncRangeState.off.tone, .quiet)
        XCTAssertNotNil(DeviceSyncRangeState.failed(.relayUnavailable).detail, "a failure says what to do")
        XCTAssertNil(DeviceSyncRangeState.upToDate.detail)
    }

    func testRowsFollowTheListedOrderAndCountLibraryItems() {
        var presentation = member()
        presentation.preferences.library = .init(skills: true)
        presentation.updateLibrary(.init(scopes: [.skills: .init(enabled: true, items: [
            .init(id: .skill("a"), relation: .same), .init(id: .skill("b"), relation: .conflict),
        ])]))
        let rows = DeviceSyncRangeRow.rows(presentation, isSyncing: false)
        XCTAssertEqual(rows.map(\.range), DeviceSyncRangeRow.order)
        let skills = rows.first { $0.range == .skills }
        XCTAssertEqual(skills?.items, 2)
        XCTAssertEqual(skills?.state, .needsAttention(1))
        XCTAssertNil(rows.first { $0.range == .usage }?.items)
        XCTAssertEqual(rows.first { $0.range == .transcripts }?.state, .off, "conversation text is off by default")
        XCTAssertNotEqual(rows[0].cadence(prepush: false), rows[3].cadence(prepush: false))
        XCTAssertNotEqual(rows[3].cadence(prepush: true), rows[3].cadence(prepush: false))
    }

    // MARK: Summary

    func testOverallStatus() {
        XCTAssertNil(DeviceSyncOverallStatus(DeviceSyncPresentation(), privacyMode: false), "nothing outside a group")
        XCTAssertEqual(DeviceSyncOverallStatus(member(), privacyMode: true)?.kind, .paused)

        var presentation = member()
        for range in DeviceSyncRange.builtIn {
            presentation.ranges[range] = .init(enabled: presentation.preferences.isEnabled(range), lastReceivedAt: now)
        }
        XCTAssertEqual(DeviceSyncOverallStatus(presentation, privacyMode: false)?.kind, .upToDate)
        XCTAssertEqual(DeviceSyncOverallStatus(presentation, privacyMode: false)?.tone, .good)

        presentation.ranges[.usage]?.hasPendingPublication = true
        presentation.ranges[.quota]?.hasPendingPublication = true
        XCTAssertEqual(DeviceSyncOverallStatus(presentation, privacyMode: false)?.kind, .waiting(2))
        presentation.operation = .syncing
        XCTAssertEqual(DeviceSyncOverallStatus(presentation, privacyMode: false)?.kind, .syncing)

        presentation.ranges[.sessions]?.lastError = .relayUnavailable
        presentation.ranges[.sessions]?.enabled = true
        XCTAssertEqual(DeviceSyncOverallStatus(presentation, privacyMode: false)?.kind, .attention(1))

        // The relay being away is quiet, not alarming; the group's own trouble is not.
        XCTAssertEqual(DeviceSyncOverallStatus(member(.relayUnreachable), privacyMode: false)?.kind, .offline)
        XCTAssertEqual(DeviceSyncOverallStatus(member(.relayUnreachable), privacyMode: false)?.tone, .quiet)
        XCTAssertEqual(DeviceSyncOverallStatus(member(.revoked), privacyMode: false)?.kind, .issue(.removed))
        XCTAssertEqual(DeviceSyncOverallStatus(member(.revoked), privacyMode: false)?.tone, .attention)
    }

    func testSummaryWordsUseTheLastSync() {
        let status = DeviceSyncOverallStatus(kind: .upToDate, lastSync: now.addingTimeInterval(-600))
        XCTAssertNotEqual(status.title(now: now), DeviceSyncOverallStatus(kind: .upToDate, lastSync: nil).title(now: now))
        XCTAssertEqual(DeviceSyncWhen.text(now.addingTimeInterval(30), now: now), DeviceSyncWhen.text(now, now: now),
                       "a clock ahead of this one reads as just now")
    }

    // MARK: Remote rows

    func testSessionChipMarksRemoteRowsAndThisMacOnlyWhenAmbiguous() {
        let devices = DeviceSyncDevice.list(SyncDeviceSnapshot(local: .current, details: [
            info("local", "Studio", local: true), info("peer", "Office"),
        ]))
        XCTAssertNil(DeviceSyncSessionChip.chip(for: nil, filter: .all, devices: devices))
        XCTAssertNil(DeviceSyncSessionChip.chip(for: .init(deviceID: "local", isRemote: false), filter: .all, devices: devices))
        XCTAssertEqual(DeviceSyncSessionChip.chip(for: nil, filter: .devices(["local", "peer"]), devices: devices), .thisMac)
        XCTAssertEqual(DeviceSyncSessionChip.chip(for: .init(deviceID: "peer", isRemote: true), filter: .all, devices: devices),
                       .device(name: "Office", platform: .mac))
        // A device the list no longer has still gets its reported name.
        XCTAssertEqual(DeviceSyncSessionChip.chip(for: .init(deviceID: "gone", deviceName: "Old", isRemote: true),
                                                  filter: .all, devices: devices)?.name, "Old")
    }

    func testTranscriptStates() {
        XCTAssertEqual(DeviceSyncTranscriptState(.requested(peerOffline: false)), .waiting(peerOffline: false))
        XCTAssertTrue(DeviceSyncTranscriptState(.requested(peerOffline: false)).asksAgain)
        XCTAssertFalse(DeviceSyncTranscriptState(.requested(peerOffline: true)).asksAgain, "an asleep device is not polled")
        XCTAssertEqual(DeviceSyncTranscriptState(.sharingDisabled), .notShared)
        for state in [DeviceSyncTranscriptState.waiting(peerOffline: true), .notShared, .notFound, .unavailable] {
            XCTAssertNotNil(state.title(device: "Office"))
            XCTAssertNotNil(state.detail(device: "Office"), "every case says what to do")
        }
        XCTAssertNil(DeviceSyncTranscriptState.fetching.detail(device: "Office"))
    }

    func testRemoteTextIsPlainAndBounded() {
        let text = DeviceSyncRemoteText.plain("a\u{202E}b\u{0007}c\nd", limit: 100)
        XCTAssertEqual(text, "abc\nd")
        XCTAssertEqual(DeviceSyncRemoteText.plain(String(repeating: "x", count: 50), limit: 10), String(repeating: "x", count: 10) + "…")
    }

    // MARK: Quotas

    func testNewerRemoteQuotaWinsTheCardFigures() {
        let origin = DeviceSyncOrigin(deviceID: "peer", deviceName: "Office", isRemote: true)
        let remote = DeviceSyncQuotaSnapshot(accountHash: "h", tool: .devin, plan: nil, buckets: [
            .init(id: "daily", title: "Daily", shortLabel: "D", usedPercent: 61, resetAt: now),
            .init(id: "weekly", title: "Weekly", shortLabel: "W", usedPercent: nil),
        ], fetchedAt: now, source: origin)
        let selection = DeviceSyncQuotaSelection(preferredRemoteByLocalAccountID: ["acct": remote])
        XCTAssertNotNil(selection.newerRemote(accountID: "acct", localFetchedAt: now.addingTimeInterval(-60)))
        XCTAssertNil(selection.newerRemote(accountID: "acct", localFetchedAt: now.addingTimeInterval(60)))
        XCTAssertNotNil(selection.newerRemote(accountID: "acct", localFetchedAt: nil), "never read here")
        XCTAssertNil(selection.newerRemote(accountID: "other", localFetchedAt: nil))

        let local = [QuotaBucket(id: "daily", title: "Daily", shortLabel: "D", usedPercent: 10, resetAt: nil),
                     QuotaBucket(id: "weekly", title: "Weekly", shortLabel: "W", usedPercent: 20, resetAt: nil)]
        let merged = DeviceSyncQuotaOverlay.buckets(local, remote: remote)
        XCTAssertEqual(merged.map(\.usedPercent), [61, 20], "an unreported figure keeps this Mac's")
        XCTAssertEqual(merged[0].resetAt, now)
        XCTAssertEqual(DeviceSyncQuotaOverlay.buckets(local, remote: nil), local)
    }

    func testMissingSyncedPercentPreservesMeasuredValuesAndUnknownState() throws {
        let remote = DeviceSyncQuotaSnapshot(accountHash: "h", tool: .devin, plan: nil,
            buckets: [.init(id: "day", title: "Day", shortLabel: "D", usedPercent: nil)],
            fetchedAt: now, source: .init(deviceID: "peer", isRemote: true))
        let local = AccountQuota(accountId: "acct", tool: .devin, buckets: [
            QuotaBucket(id: "day", title: "Day", shortLabel: "D", usedPercent: 47)])
        XCTAssertEqual(remote.overlay(on: local, accountID: "acct").buckets, local.buckets)
        let unknown = try XCTUnwrap(remote.overlay(on: nil, accountID: "acct").buckets.first)
        XCTAssertFalse(unknown.hasPercentage)
        XCTAssertFalse(unknown.supportsForecast)
        let next = DeviceSyncQuotaSnapshot(accountHash: "h", tool: .devin, plan: nil,
            buckets: [.init(id: "day", title: "Day", shortLabel: "D", usedPercent: nil,
                            resetAt: now, windowSeconds: 86_400, notStarted: true)],
            fetchedAt: now, source: .init(deviceID: "peer", isRemote: true))
        let moved = try XCTUnwrap(next.overlay(on: local, accountID: "acct").buckets.first)
        XCTAssertEqual(moved.resetAt, now)
        XCTAssertTrue(moved.notStarted)
        XCTAssertFalse(moved.hasPercentage)
    }

    // MARK: Overview

    private func totals(_ cost: Double) -> CostTotals {
        CostTotals(allTimeCostUSD: cost * 10, todayCostUSD: cost, yesterdayCostUSD: cost, last7DaysCostUSD: cost * 7,
                   last30DaysCostUSD: cost * 30, allTimeTokens: Int(cost) * 1000, todayTokens: Int(cost) * 10,
                   yesterdayTokens: 0, last7DaysTokens: 0, last30DaysTokens: 0, peakDayCostUSD: cost, peakDayTokens: Int(cost))
    }

    func testOverviewScopeLeavesASingleDeviceAlone() {
        let devices = DeviceSyncDevice.list(SyncDeviceSnapshot(local: .current, details: [
            info("local", "Studio", local: true), info("a", "Office"), info("b", "Air"),
        ]))
        XCTAssertNil(OverviewDeviceBreakdown(.init(total: totals(1), byDevice: ["local": totals(1)]), devices: devices))
        XCTAssertNil(OverviewDeviceBreakdown(.init(total: .empty, byDevice: [:]), devices: devices))

        let overview = DeviceSyncCostOverview(total: totals(9), byDevice: ["local": totals(1), "a": totals(5), "b": totals(3)])
        let breakdown = OverviewDeviceBreakdown(overview, devices: devices)
        XCTAssertEqual(breakdown?.entries.map(\.id), ["local", "a", "b"], "This Mac first, then by cost")
        XCTAssertEqual(breakdown?.deviceCount, 3)
        XCTAssertEqual(breakdown?.local, totals(1))
        XCTAssertEqual(breakdown?.total, totals(9))
        XCTAssertEqual(breakdown?.remote.todayCostUSD, 8)
        XCTAssertEqual(breakdown?.remote.peakDayCostUSD, 5, "a peak is the larger, never the sum")
        XCTAssertNotEqual(breakdown?.chipTitle(scope: .allDevices), breakdown?.chipTitle(scope: .thisMac))

        // Before this Mac knows its own id the local share sits under the placeholder.
        let early = OverviewDeviceBreakdown(.init(total: totals(2), byDevice: [UsageDeviceSelection.localIdentifier: totals(1),
                                                                               "a": totals(1)], legacyProbes: totals(1)),
                                            devices: [])
        XCTAssertEqual(early?.entries.first?.isLocal, true)
        XCTAssertEqual(early?.entries.count, 3, "old remote machines are their own line")
    }

    // MARK: Library

    private func candidate(_ item: DeviceSyncLibraryItemID, _ hash: String = "r") -> DeviceSyncLibraryCandidate {
        .init(selection: .init(item: item, deviceID: "peer", hash: hash), isLeading: true,
              files: .init(added: ["a"], removed: [], modified: ["SKILL.md", "b"]))
    }

    private func entry(_ relation: DeviceSyncLibraryRelation, local: String? = "l", removedBy: Set<String> = [],
                       dismissed: Bool = false, issue: DeviceSyncLibraryError? = nil, candidates: Bool = true,
                       notice: DeviceSyncLibraryNotice? = nil) -> DeviceSyncLibraryEntry {
        let item = DeviceSyncLibraryItemID.skill("s")
        return DeviceSyncLibraryEntry(item: item, source: .init(id: item, relation: relation, localHash: local,
            candidates: candidates ? [candidate(item)] : [], removedBy: removedBy, dismissed: dismissed, issue: issue, notice: notice),
            excluded: false, names: ["peer": "Office"])
    }

    func testLibraryRelationsBecomeChipsAndChoices() {
        XCTAssertEqual(entry(.same).chip, .inSync)
        XCTAssertEqual(entry(.localOnly, candidates: false).chip, .shared)
        XCTAssertEqual(entry(.localAhead).chip, .newerHere)
        XCTAssertEqual(entry(.remoteAhead).chip, .update(device: "Office"))
        XCTAssertEqual(entry(.remoteAhead).choices, [.useTheirs, .keepMine, .stopSyncing])
        XCTAssertEqual(entry(.conflict).chip, .conflict)
        XCTAssertEqual(entry(.conflict).choices, [.useTheirs, .keepMine, .keepBoth, .stopSyncing])
        XCTAssertEqual(entry(.remoteOnly, local: nil).chip, .onlyOn(device: "Office"))
        XCTAssertEqual(entry(.remoteOnly, local: nil).choices, [.install, .notNow])
        XCTAssertEqual(entry(.same, removedBy: ["peer"]).chip, .removedOn(device: "Office"))
        let removed = entry(.localOnly, removedBy: ["peer"], candidates: false)
        XCTAssertEqual(removed.choices, [.removeLocal, .keepLocalCopy, .stopSyncing])
        XCTAssertEqual(removed.action(.removeLocal), .removeLocal(.skill("s"), expectedLocalHash: "l", devices: ["peer"]))
        XCTAssertEqual(removed.action(.keepLocalCopy), .acknowledgeRemoval(.skill("s"), devices: ["peer"]))
        XCTAssertEqual(entry(.same, local: nil, removedBy: ["peer"], candidates: false).chip, .inSync)
        XCTAssertEqual(entry(.conflict).conflictExplanation, L10n.Settings.DeviceSync.Library.Explain.conflict(device: "Office"))
        let skill = DeviceSyncLibraryItemID.skill("s")
        let unrelated = DeviceSyncLibraryEntry(item: skill, source: .init(id: skill, relation: .conflict, localHash: "l",
            candidates: [candidate(skill)], unrelatedDeviceIDs: ["peer"]), excluded: false, names: ["peer": "Office"])
        XCTAssertEqual(unrelated.conflictExplanation, L10n.Settings.DeviceSync.Attention.Problem.neverMatched(devices: "Office"))
        XCTAssertEqual(entry(.remoteAhead, dismissed: true).chip, .kept)
        XCTAssertEqual(entry(.same, issue: .tooLarge).chip, .problem(.tooLarge))
        XCTAssertEqual(entry(.localOnly, candidates: false, notice: .linkedSource).chip, .notSynced,
                       "linked and built-in skills are withheld on purpose")
        XCTAssertEqual(DeviceSyncLibraryEntry(item: .skill("x"), source: nil, excluded: true, names: [:]).choices, [.startSyncing])
        XCTAssertEqual(entry(.conflict).fileSummary?.isEmpty, false)

        XCTAssertTrue(DeviceSyncLibraryChip.conflict.isPending)
        XCTAssertFalse(DeviceSyncLibraryChip.inSync.isPending)
        XCTAssertEqual(DeviceSyncLibraryChip.conflict.tone, .attention)

        // Settings and instructions offer no per-item switch.
        let setting = DeviceSyncLibraryEntry(item: .setting(.language), source: .init(id: .setting(.language),
            relation: .remoteAhead, localHash: "l", candidates: [candidate(.setting(.language))]), excluded: false, names: [:])
        XCTAssertEqual(setting.choices, [.useTheirs, .keepMine])
    }

    func testChoicesBecomeCoreActions() {
        guard case let .confirmInstall(selection)? = entry(.remoteOnly, local: nil).action(.install) else {
            return XCTFail("install confirms by name")
        }
        XCTAssertEqual(selection.hash, "r")
        guard case let .adopt(_, expected)? = entry(.remoteAhead).action(.useTheirs) else { return XCTFail() }
        XCTAssertEqual(expected, "l")
        guard case let .keepLocal(_, hash, remotes)? = entry(.conflict).action(.keepMine) else { return XCTFail() }
        XCTAssertEqual(hash, "l")
        XCTAssertEqual(remotes, ["r"])
        guard case .deferInstall? = entry(.remoteOnly, local: nil).action(.notNow) else { return XCTFail("not now dismisses") }
        guard case .keepBoth? = entry(.conflict).action(.keepBoth) else { return XCTFail() }
        guard case let .excludeSkill(name, excluded)? = entry(.same).action(.stopSyncing) else { return XCTFail() }
        XCTAssertEqual(name, "s")
        XCTAssertTrue(excluded)
        XCTAssertNil(entry(.localOnly, candidates: false).action(.keepMine), "nothing to keep against")
    }

    func testAttentionListDrivesScopeAndOverallCounts() {
        let item = DeviceSyncLibraryItemID.skill("offered")
        let skills = DeviceSyncLibraryScopeStatus(enabled: true, items: [
            .init(id: .skill("link"), relation: .conflict, notice: .symbolicLink(path: "nested/link")),
            .init(id: .skill("removed"), relation: .localOnly, localHash: "l", removedBy: ["peer"]),
            .init(id: item, relation: .remoteOnly, candidates: [candidate(item)], needsConfirmation: true),
        ])
        var presentation = member()
        presentation.ranges[.sessions] = .init(enabled: true, lastError: .storage)
        presentation.updateLibrary(.init(scopes: [.skills: skills]))
        XCTAssertEqual(presentation.attentionItems.map(\.id),
                       ["range/session/error", "library/skill/offered/new", "library/skill/removed/removed"])
        XCTAssertEqual(presentation.attentionItems.last?.actions.first,
                       .library(.removeLocal(.skill("removed"), expectedLocalHash: "l", devices: ["peer"])))
        XCTAssertEqual(DeviceSyncOverallStatus(presentation, privacyMode: false)?.kind, .attention(3))
        XCTAssertEqual(skills.pendingCount, 2)
        XCTAssertEqual(DeviceSyncRangeRow.rows(presentation, isSyncing: false).first { $0.range == .skills }?.state, .needsAttention(2))
    }

    func testSkillEntriesIncludeExcludedSkills() {
        let status = DeviceSyncLibraryStatus(scopes: [.skills: .init(enabled: true, items: [
            .init(id: .skill("a"), relation: .same),
        ], excludedSkills: ["b"])])
        let entries = DeviceSyncLibraryEntry.skills(status, names: [:])
        XCTAssertEqual(entries["a"]?.chip, .inSync)
        XCTAssertEqual(entries["b"]?.chip, .notSynced)
        XCTAssertTrue(DeviceSyncLibraryEntry.skills(.init(scopes: [.skills: .init(enabled: false)]), names: [:]).isEmpty)
    }

    func testSectionResolution() {
        let conflicts = [DeviceSyncLibrarySectionConflict(id: "1", title: "## A", ancestor: nil, local: "mine", remote: "theirs"),
                         DeviceSyncLibrarySectionConflict(id: "2", title: nil, ancestor: nil, local: "x", remote: nil)]
        var resolution = DeviceSyncSectionResolution(conflicts: conflicts, choices: ["1": .remote, "stale": .local])
        XCTAssertEqual(resolution.choices.keys.sorted(), ["1"], "a choice for a section that is gone is dropped")
        XCTAssertFalse(resolution.isComplete)
        XCTAssertEqual(resolution.remaining, 1)
        XCTAssertEqual(resolution.result(conflicts[0]), .some("theirs"))
        XCTAssertNil(resolution.result(conflicts[1]) ?? nil)
        resolution.choices["2"] = .remote
        XCTAssertTrue(resolution.isComplete)
        XCTAssertEqual(resolution.result(conflicts[1]), .some(nil), "the chosen side deleted the section")
        XCTAssertEqual(resolution.title(conflicts[0]), "## A")
    }

    func testOnlyTheNewestChangeCanBeUndone() {
        let first = DeviceSyncLibraryActivity(time: now, sourceDeviceID: "peer", item: .skill("a"), action: .update)
        let older = DeviceSyncLibraryActivity(time: now - 60, sourceDeviceID: "peer", item: .instructions, action: .merge)
        let rows = DeviceSyncActivityRow.rows(.init(activities: [first, older], canUndo: true), names: ["peer": "Office"])
        XCTAssertEqual(rows.map(\.canUndo), [true, false])
        XCTAssertEqual(rows[1].title, "AGENTS.md")
        let undone = DeviceSyncLibraryActivity(time: now, sourceDeviceID: "peer", item: .skill("a"), action: .update, undone: true)
        XCTAssertEqual(DeviceSyncActivityRow.rows(.init(activities: [undone, older], canUndo: true), names: [:]).map(\.canUndo),
                       [false, true])
        XCTAssertEqual(DeviceSyncActivityRow.rows(.init(activities: [first], canUndo: false), names: [:]).map(\.canUndo), [false])
    }

    // MARK: Usage page

    func testUsageSubtitleNamesWhatItCovers() {
        let devices = DeviceSyncDevice.list(SyncDeviceSnapshot(local: .current, details: [
            info("local", "Studio", local: true), info("peer", "Office"),
        ]))
        let local = UsageDeviceFilter(devices: [devices[0]])
        XCTAssertEqual(local.subtitle(for: .all), local.subtitle(for: .local), "one device reads as before")
        let both = UsageDeviceFilter(devices: devices)
        XCTAssertNotEqual(both.subtitle(for: .all), both.subtitle(for: .local))
        XCTAssertEqual(both.subtitle(for: .devices(["local"])), both.subtitle(for: .local))
        XCTAssertTrue(both.subtitle(for: .devices(["peer"])).contains("Office"))
    }
}
