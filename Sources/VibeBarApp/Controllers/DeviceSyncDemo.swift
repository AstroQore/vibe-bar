import Foundation
import VibeBarCore

/// Reproducible screenshots of device sync, gated by the synthetic home:
/// `VIBEBAR_DEMO_DEVICE_SYNC=<scenario>` gives the app an invented state, and
/// Settings › Device Sync opens the sheet that state belongs to.
@MainActor
enum DeviceSyncDemo {
    private enum Scenario: String {
        case none
        // In a group; the second line is one state of this Mac each.
        case members
        case offline, keys, removed, identity, conflict, incomplete
        // In a group with everything on: all up to date, changes waiting,
        // things that need the person, and conversation text off.
        case healthy, waiting, attention, quiet
        // Part way in, without a sheet.
        case joining, recovering
        // Sheets.
        case join, number, joined, invite, approve, key, relay, recover, choose
    }

    private static let scenario: Scenario = {
        guard DemoMode.isEnabled else { return .none }
        return ProcessInfo.processInfo.environment["VIBEBAR_DEMO_DEVICE_SYNC"].flatMap(Scenario.init) ?? .none
    }()

    static var startsAtRelay: Bool { scenario == .relay }

    private static var didTakeSheet = false

    static func takeSheet() -> DeviceSyncFlow? {
        guard !didTakeSheet else { return nil }
        didTakeSheet = true
        switch scenario {
        case .join, .number, .joined: return .join
        case .invite, .approve: return .add
        case .key, .relay: return .first
        case .recover, .choose: return .recover
        case .none, .members, .offline, .keys, .removed, .identity, .conflict, .incomplete, .joining, .recovering,
             .healthy, .waiting, .attention, .quiet:
            return nil
        }
    }

    static var presentation: DeviceSyncPresentation? {
        var state = DeviceSyncPresentation()
        switch scenario {
        case .none: return nil
        case .join, .recover: return state
        case .members, .joined: state = members(.current)
        case .healthy, .waiting, .attention, .quiet: state = synced(scenario)
        case .offline: state = members(.relayUnreachable)
        case .removed: state = members(.revoked)
        case .identity: state = members(.identityInUse)
        case .conflict: state = members(.conflict)
        case .incomplete: state = members(.incomplete)
        case .keys: state.status = SyncDeviceSnapshot(local: .keysUnavailable)
        case .recovering: state.status = SyncDeviceSnapshot(local: .unknown)
        case .joining, .number:
            state.verification = "042917"
            if scenario == .number { state.operation = .awaitingApproval }
        case .invite, .approve:
            state = members(.current)
            state.invitation = "VB2-" + String(repeating: "0G2T9QK4M7XA", count: 16)
            state.operation = .awaitingJoiner
            if scenario == .approve {
                state.joinRequest = SyncPairingRequest(name: "New MacBook", kind: .full, check: "042917")
                state.operation = nil
            }
        case .key, .relay:
            state.bootstrap = DeviceSyncBootstrapInfo(
                signingPublicKey: "B" + String(repeating: "Ex4mPl3-", count: 10) + "sign00",
                agreementPublicKey: "B" + String(repeating: "Ex4mPl3-", count: 10) + "agre00",
                recoveryCode: Array(repeating: ["EXAM", "P1E0", "KEY0"], count: 5).flatMap { $0 }.prefix(14).joined(separator: "-")
            )
        case .choose:
            state.recoveryDevices = [id(2): .full, id(3): .full, id(4): .source]
        }
        #if DEBUG
        if let shared = SharedUsageDemo.state {
            state.sharedUsage = shared
            state.stuckUsageQuestions = SharedUsageDemo.stuck
        }
        if SharedUsageDemo.look == .noUsage { state.preferences.syncUsage = false }
        #endif
        return state
    }

    private static func id(_ number: Int) -> String { "a\(number)c4e8d0-0000-4000-8000-00000000000\(number)" }

    private static func members(_ local: SyncDeviceState) -> DeviceSyncPresentation {
        let now = Int64(Date().timeIntervalSince1970)
        let details = [
            SyncDeviceInfo(id: id(1), name: "Studio Mac", platform: "macos", version: "1.11.0", at: now - 130,
                           isLocal: true, state: local),
            SyncDeviceInfo(id: id(2), name: "Travel MacBook", platform: "macos", version: "1.11.0", at: now - 3 * 3600,
                           isLocal: false, state: .asleep),
            SyncDeviceInfo(id: id(3), name: "Office Mac mini", platform: "macos", version: "1.11.0", at: now - 40,
                           isLocal: false, state: .current),
            SyncDeviceInfo(id: id(4), name: "Build Server", platform: "linux", version: "1.11.0", at: now - 600,
                           isLocal: false, state: .incomplete),
            SyncDeviceInfo(id: id(5), name: "Old MacBook Air", platform: "macos", version: "1.10.6", at: now - 5 * 86_400,
                           isLocal: false, state: .stale),
            SyncDeviceInfo(id: id(6), name: "Loaner iMac", platform: "macos", version: "1.10.6", at: now - 40 * 86_400,
                           isLocal: false, state: .revoked),
        ]
        let totals: [(String, [Double])] = [
            (id(1), [18.42, 96.1, 361.3]), (id(2), [0, 41.8, 188.0]), (id(3), [6.05, 52.4, 240.9]),
            (id(4), [2.31, 17.7, 64.2]), (id(5), [0, 0, 9.6]), (id(6), [0, 0, 21.4]),
        ]
        var state = DeviceSyncPresentation(
            status: SyncDeviceSnapshot(
                local: local,
                devices: Dictionary(uniqueKeysWithValues: details.map { ($0.id, $0.state) }),
                details: details
            ),
            usage: Dictionary(uniqueKeysWithValues: totals.map { id, cost in
                (id, DeviceUsageTotals(today: metrics(cost[0]), last7Days: metrics(cost[1]), last30Days: metrics(cost[2])))
            }),
            preferences: DeviceSyncPreferences(
                excludedDirectories: [RealHomeDirectory.path + "/Code/private-notes", "/Volumes/Work/clients"],
                excludedCostDevices: [id(6)]
            )
        )
        if local == .identityInUse || local == .revoked { state.usage = [:] }
        return state
    }

    private static func metrics(_ dollars: Double) -> UsageSummaryMetrics {
        let tokens = Int64(dollars * 930_000)
        return UsageSummaryMetrics(
            requests: Int(dollars * 6), unpricedRequests: 0, costMicros: Int64(dollars * 1_000_000),
            freshInput: tokens / 20, output: tokens / 25, cacheRead: tokens * 5 / 6, cacheCreation: tokens / 12
        )
    }
}

// MARK: - Everything that syncs

extension DeviceSyncDemo {
    private static var isSynced: Bool { [.healthy, .waiting, .attention, .quiet].contains(scenario) }

    /// What a capture opens by itself (`VIBEBAR_DEMO_SYNC_OPEN`): a Settings
    /// card to scroll to, the overview's devices, a skill's sync sheet, the
    /// offered skills, or AGENTS.md's conflict.
    static var opens: String? {
        guard isSynced else { return nil }
        return ProcessInfo.processInfo.environment["VIBEBAR_DEMO_SYNC_OPEN"]
    }

    /// The n-th remote row the Sessions page opens by itself
    /// (`VIBEBAR_DEMO_REMOTE_SESSION=<n>`).
    static var remoteSessionPick: Int? {
        guard isSynced else { return nil }
        return ProcessInfo.processInfo.environment["VIBEBAR_DEMO_REMOTE_SESSION"].flatMap(Int.init)
    }

    private static func ago(_ seconds: TimeInterval) -> Date { Date().addingTimeInterval(-seconds) }

    private static func synced(_ scenario: Scenario) -> DeviceSyncPresentation {
        var base = members(.current)
        var preferences = base.preferences
        preferences.shareTranscripts = scenario != .quiet
        preferences.prepushTranscripts = scenario == .healthy
        preferences.library = DeviceSyncLibraryPreferences(skills: true, instructions: true, settings: scenario != .quiet)
        let library = library(scenario, preferences: preferences.library)
        var state = DeviceSyncPresentation(status: base.status, usage: base.usage, preferences: preferences,
                                           quota: quota(), library: library)
        func range(_ range: DeviceSyncRange, sent: TimeInterval?, received: TimeInterval?, bytes: Int64,
                   pending: Bool = false, error: DeviceSyncFailure? = nil) {
            state.ranges[range] = DeviceSyncRangeStatus(enabled: preferences.isEnabled(range),
                lastPublishedAt: sent.map(ago), lastReceivedAt: received.map(ago), records: 1, bytes: bytes,
                hasPendingPublication: pending, interval: .seconds(range == .transcripts ? 2 : 60), lastError: error)
        }
        range(.usage, sent: 70, received: 50, bytes: 2_412_000, pending: scenario == .waiting)
        range(.quota, sent: 130, received: 95, bytes: 18_400,
              error: scenario == .attention ? .relayUnavailable : nil)
        range(.sessions, sent: 70, received: 50, bytes: 386_000, pending: scenario == .waiting)
        range(.transcripts, sent: 900, received: 310, bytes: 5_820_000)
        if scenario == .waiting { state.operation = nil }
        base = state
        base.lastManualSync = ago(65)
        return base
    }

    private static func quota() -> DeviceSyncQuotaSelection {
        let office = DeviceSyncOrigin(deviceID: id(3), deviceName: "Office Mac mini", isRemote: true)
        let devin = DeviceSyncQuotaSnapshot(accountHash: "demo", tool: .devin, plan: "Pro", buckets: [
            DeviceSyncQuotaBucket(id: "daily", title: "Daily", shortLabel: "Daily", usedPercent: 61,
                                  resetAt: Date().addingTimeInterval(8 * 3600), windowSeconds: 86_400, notStarted: false),
            DeviceSyncQuotaBucket(id: "weekly", title: "Weekly", shortLabel: "Weekly", usedPercent: 34,
                                  resetAt: Date().addingTimeInterval(4 * 86_400), windowSeconds: 604_800, notStarted: false),
        ], fetchedAt: ago(120), source: office)
        return DeviceSyncQuotaSelection(localDevice: DeviceSyncOrigin(deviceID: id(1), deviceName: "Studio Mac", isRemote: false),
                                        preferredRemoteByLocalAccountID: ["local-devin": devin])
    }

    // MARK: Library

    private static func library(_ scenario: Scenario, preferences: DeviceSyncLibraryPreferences) -> DeviceSyncLibraryStatus {
        let hash = { (seed: String) in String(repeating: seed, count: 64).prefix(64).description }
        func pick(_ item: DeviceSyncLibraryItemID, _ device: Int, _ seed: String, files: DeviceSyncLibraryFileDiff? = nil,
                  sections: [DeviceSyncLibrarySectionConflict] = [], setting: DeviceSyncLibrarySettingDiff? = nil,
                  choices: [String: DeviceSyncLibrarySectionChoice] = [:]) -> DeviceSyncLibraryCandidate {
            DeviceSyncLibraryCandidate(selection: .init(item: item, deviceID: id(device), hash: hash(seed)), isLeading: true,
                                       files: files, sections: sections, setting: setting, sectionChoices: choices)
        }
        func skill(_ name: String, _ relation: DeviceSyncLibraryRelation, device: Int = 3, files: DeviceSyncLibraryFileDiff? = nil,
                   removedBy: Set<Int> = [], confirm: Bool = false, dismissed: Bool = false) -> DeviceSyncLibraryItem {
            let item = DeviceSyncLibraryItemID.skill(name)
            let candidates = relation == .localOnly ? [] : [pick(item, device, relation == .same ? "a" : "b", files: files)]
            return DeviceSyncLibraryItem(id: item, relation: relation, localHash: relation == .remoteOnly ? nil : hash("a"),
                                         candidates: candidates, removedBy: Set(removedBy.map(id)),
                                         needsConfirmation: confirm, dismissed: dismissed)
        }
        let calm = ["agents-sdk", "cloudflare", "cloudflare-email-service", "docx", "durable-objects", "frontend-design",
                    "gh-address-comments", "jupyter-notebook", "playwright", "pptx", "sandbox-sdk", "skill-creator",
                    "swift-concurrency-review", "turnstile-spin", "vibe-bar", "web-perf", "workers-best-practices"]
        var skills = calm.map { skill($0, .same) }
        skills.append(skill("release-notes", .localOnly))
        var excluded: Set<String> = []
        var instructions = DeviceSyncLibraryItem(id: .instructions, relation: .same, localHash: hash("a"),
                                                 candidates: [pick(.instructions, 3, "a")])
        var settings = DeviceSyncLibrarySetting.allCases.map {
            DeviceSyncLibraryItem(id: .setting($0), relation: .same, localHash: hash("a"), candidates: [pick(.setting($0), 3, "a")])
        }
        if scenario == .attention {
            skills.append(skill("code-review", .remoteAhead, files: .init(added: ["references/naming.md"],
                                                                         modified: ["SKILL.md"])))
            skills.append(skill("dataviz", .conflict, device: 2, files: .init(added: ["palettes/print.json"],
                removed: ["scripts/old_validator.py"], modified: ["SKILL.md", "references/palette.md"])))
            skills.append(skill("harness-dispatch", .localAhead))
            skills.append(skill("pdf", .same, removedBy: [2]))
            skills.append(skill("xlsx", .remoteAhead, dismissed: true))
            skills.append(skill("incident-runbook", .remoteOnly, confirm: true))
            skills.append(skill("sql-explain", .remoteOnly, device: 2, confirm: true))
            skills.append(skill("figma-handoff", .remoteOnly, confirm: true))
            excluded = ["wrangler"]
            instructions = DeviceSyncLibraryItem(id: .instructions, relation: .conflict, localHash: hash("a"), candidates: [
                pick(.instructions, 2, "c", sections: [
                    DeviceSyncLibrarySectionConflict(id: "## Commits", title: "## Commits", ancestor: "Use imperative subjects.\n",
                        local: "Use imperative subjects of at most 70 characters.\nNo conventional prefixes.\n",
                        remote: "Use imperative subjects.\nEnd every message with a Co-Authored-By trailer.\n"),
                    DeviceSyncLibrarySectionConflict(id: "## Tests", title: "## Tests", ancestor: "Run the unit tests.\n",
                        local: "Run swift test -j 6 before you push.\n", remote: nil),
                ], choices: ["## Commits": .remote]),
            ])
            settings = settings.map { item in
                guard item.id == .setting(.displayMode) else { return item }
                return DeviceSyncLibraryItem(id: item.id, relation: .remoteAhead, localHash: hash("a"),
                    candidates: [pick(item.id, 2, "d", setting: .init(local: .displayMode(.used), remote: .displayMode(.remaining)))])
            }
        } else {
            skills.append(skill("code-review", .same))
            skills.append(skill("dataviz", .same))
            skills.append(skill("harness-dispatch", .same))
            skills.append(skill("pdf", .same))
            skills.append(skill("xlsx", .same))
        }
        let published = ago(70), received = ago(50)
        let scopes: [DeviceSyncLibraryScope: DeviceSyncLibraryScopeStatus] = [
            .skills: .init(enabled: preferences.skills, lastPublished: published, lastReceived: received,
                           items: skills.sorted { "\($0.id)" < "\($1.id)" }, excludedSkills: excluded),
            .instructions: .init(enabled: preferences.instructions, lastPublished: ago(3 * 3600), lastReceived: ago(1800),
                                 items: [instructions]),
            .settings: .init(enabled: preferences.settings, lastPublished: ago(86_400), lastReceived: ago(5400),
                             items: preferences.settings ? settings : []),
        ]
        let activities = [
            DeviceSyncLibraryActivity(time: ago(1500), sourceDeviceID: id(3), item: .skill("swift-concurrency-review"),
                                      action: .update, automatic: true),
            DeviceSyncLibraryActivity(time: ago(5400), sourceDeviceID: id(2), item: .setting(.language), action: .adopt),
            DeviceSyncLibraryActivity(time: ago(3 * 3600), sourceDeviceID: id(3), item: .instructions, action: .merge,
                                      automatic: true),
            DeviceSyncLibraryActivity(time: ago(26 * 3600), sourceDeviceID: id(3), item: .skill("web-perf"), action: .install),
            DeviceSyncLibraryActivity(time: ago(50 * 3600), sourceDeviceID: id(2), item: .skill("docx"), action: .keepBoth,
                                      undone: true),
        ]
        return DeviceSyncLibraryStatus(scopes: scopes, activities: activities, canUndo: true)
    }

    // MARK: Sessions and conversations

    private static let remoteSessions: [DeviceSyncSessionRow] = {
        let devices = [3: "Office Mac mini", 2: "Travel MacBook", 4: "Build Server"]
        let rows: [(Int, SessionProvider, Harness, String, String, String, TimeInterval)] = [
            (3, .claude, .claudeCode, "Fix the relay retry back-off", "~/Code/relay", "claude-opus-4-7", 9 * 60),
            (2, .codex, .codex, "Draft the 1.11 release notes", "~/Code/vibe-bar", "gpt-5.5", 47 * 60),
            (4, .codex, .codex, "Nightly dependency audit", "/srv/ci/workspace", "gpt-5.5-mini", 2 * 3600),
            (3, .claude, .claudeCode, "Profile the heatmap redraw (slow)", "~/Code/vibe-bar", "claude-sonnet-4-6", 3 * 3600),
            (3, .gemini, .geminiCLI, "Summarise the incident timeline", "~/Notes/incidents", "gemini-3-pro", 6 * 3600),
            (2, .claude, .claudeCode, "Tidy the onboarding copy", "~/Code/site", "claude-opus-4-7", 26 * 3600),
            (3, .codex, .codex, "Port the exporter to async/await", "~/Code/exporter", "gpt-5.5", 30 * 3600),
            (4, .grok, .grokBuild, "Benchmark the cache warm-up", "/srv/ci/bench", "grok-4", 52 * 3600),
            (2, .codex, .codex, "Review the pricing table update", "~/Code/vibe-bar", "gpt-5.5", 4 * 86_400),
            (3, .claude, .claudeCode, "Write the backup restore runbook", "~/Code/ops", "claude-opus-4-7", 6 * 86_400),
        ]
        return rows.enumerated().map { index, row in
            let source = DeviceSyncOrigin(deviceID: id(row.0), deviceName: devices[row.0], isRemote: true)
            let summary = SessionSummary(provider: row.1, sessionID: "demo-remote-\(index)\(row.3.contains("slow") ? "-slow" : "")",
                harness: row.2, model: row.5, title: row.3.replacingOccurrences(of: " (slow)", with: ""), projectDir: row.4,
                createdAt: ago(row.6 + 1800), lastActiveAt: ago(row.6), sourcePath: "remote/\(id(row.0))",
                messageCount: 24 + index * 7)
            return DeviceSyncSessionRow(summary: summary, source: source, totalTokens: Int64(180_000 + index * 41_000),
                                        hasTranscript: row.0 != 4)
        }
    }()

    static var sessionPreview: ((String?, SessionQueryFilter, Int, Int) async throws -> DeviceSyncSessionPage)? {
        guard isSynced else { return nil }
        return { text, filter, offset, limit in
            let needle = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let rows = remoteSessions.filter { row in
                if case let .devices(ids) = filter.devices, !ids.contains(row.deviceID) { return false }
                if filter.devices == .local { return false }
                if let harnesses = filter.harnesses, !harnesses.contains(row.summary.effectiveHarness) { return false }
                if let from = filter.from, (row.summary.lastActiveAt ?? .distantPast) < from { return false }
                return needle.isEmpty || (row.summary.title ?? "").localizedCaseInsensitiveContains(needle)
            }
            let page = Array(rows.dropFirst(offset).prefix(limit))
            return DeviceSyncSessionPage(rows: page, totalCount: rows.count, offset: offset,
                                         hasMore: offset + page.count < rows.count)
        }
    }

    static var transcriptPreview: ((String, String, SessionProvider, Duration) async -> DeviceSyncTranscriptResult)? {
        guard isSynced else { return nil }
        return { sessionID, device, _, _ in
            if sessionID.hasSuffix("-slow") {
                try? await Task.sleep(for: .seconds(600))
                return .unavailable
            }
            try? await Task.sleep(for: .milliseconds(400))
            switch device {
            case id(2): return .requested(peerOffline: true)
            case id(4): return .sharingDisabled
            default:
                guard let row = remoteSessions.first(where: { $0.summary.sessionID == sessionID }) else { return .notFound }
                return .available(DeviceSyncTranscript(session: row, messages: conversation, isExcerpt: true,
                    coverage: .init(mode: .headAndTail, headCount: 4, tailCount: 2, omittedCount: 18)))
            }
        }
    }

    private static let conversation: [SessionMessage] = {
        let lines: [(SessionRole, String)] = [
            (.user, "The relay client retries a 503 immediately and then hammers it every second. Make the back-off honour Retry-After and cap it at five minutes."),
            (.assistant, "I'll read SyncRelayClient first, then the engine's poll loop, so the cap lives in one place.\n\nThe client already parses Retry-After into rateLimitedFor; the loop ignores it and falls back to a fixed 1 s sleep."),
            (.tool, "rg -n \"rateLimitedFor\" Sources/VibeBarCore/DeviceSync\nSyncRelayClient.swift:212: case rateLimitedFor(Duration)\nDeviceSyncEngine.swift:488: catch SyncRelayError.rateLimitedFor(let wait)"),
            (.assistant, "The loop now sleeps for the larger of the server's wait and the local back-off, doubling from 2 s up to 300 s, and a wake or network change resets it."),
            (.user, "Good. Add a test with an injected clock: three 503s, then a 200."),
            (.assistant, "Added testRetryAfterIsHonouredAndCapped. It passes, and the existing poll tests are unchanged. <a href=\"https://example.com\">links</a> and **markdown** in peer text stay literal."),
        ]
        return lines.enumerated().map { SessionMessage(seq: $0.offset, role: $0.element.0, text: $0.element.1,
                                                         timestamp: ago(Double(40 - $0.offset * 5) * 60)) }
    }()

    // MARK: Overview

    /// The same per-device figures the Devices page shows, so the two agree.
    private static let demoOverview: DeviceSyncCostOverview = {
        let state = members(.current)
        func totals(_ usage: DeviceUsageTotals) -> CostTotals {
            func usd(_ metrics: UsageSummaryMetrics) -> Double { Double(metrics.costMicros ?? 0) / 1_000_000 }
            func tokens(_ metrics: UsageSummaryMetrics) -> Int { Int(metrics.realTotalTokens) }
            return CostTotals(allTimeCostUSD: usd(usage.last30Days) * 4.6, todayCostUSD: usd(usage.today),
                              yesterdayCostUSD: usd(usage.today) * 1.2, last7DaysCostUSD: usd(usage.last7Days),
                              last30DaysCostUSD: usd(usage.last30Days), allTimeTokens: tokens(usage.last30Days) * 5,
                              todayTokens: tokens(usage.today), yesterdayTokens: tokens(usage.today) * 6 / 5,
                              last7DaysTokens: tokens(usage.last7Days), last30DaysTokens: tokens(usage.last30Days),
                              peakDayCostUSD: usd(usage.last7Days) / 3, peakDayTokens: tokens(usage.last7Days) / 3)
        }
        let byDevice = state.usage.filter { !state.preferences.excludedCostDevices.contains($0.key) }.mapValues(totals)
        return DeviceSyncCostOverview(total: byDevice.values.reduce(.empty) { sum, next in
            CostTotals(allTimeCostUSD: sum.allTimeCostUSD + next.allTimeCostUSD, todayCostUSD: sum.todayCostUSD + next.todayCostUSD,
                       yesterdayCostUSD: sum.yesterdayCostUSD + next.yesterdayCostUSD,
                       last7DaysCostUSD: sum.last7DaysCostUSD + next.last7DaysCostUSD,
                       last30DaysCostUSD: sum.last30DaysCostUSD + next.last30DaysCostUSD,
                       allTimeTokens: sum.allTimeTokens + next.allTimeTokens, todayTokens: sum.todayTokens + next.todayTokens,
                       yesterdayTokens: sum.yesterdayTokens + next.yesterdayTokens,
                       last7DaysTokens: sum.last7DaysTokens + next.last7DaysTokens,
                       last30DaysTokens: sum.last30DaysTokens + next.last30DaysTokens,
                       peakDayCostUSD: max(sum.peakDayCostUSD, next.peakDayCostUSD),
                       peakDayTokens: max(sum.peakDayTokens, next.peakDayTokens))
        }, byDevice: byDevice)
    }()

    static var overviewPreview: (([ToolType]) -> DeviceSyncCostOverview)? {
        guard isSynced else { return nil }
        #if DEBUG
        return { _ in SharedUsageDemo.overview(demoOverview) }
        #else
        return { _ in demoOverview }
        #endif
    }

    static var sharedActivity: SharedUsageActivity {
        #if DEBUG
        SharedUsageDemo.activity
        #else
        .init()
        #endif
    }

    static var libraryPreview: (any DeviceSyncLibraryControlling)? {
        guard isSynced, let state = presentation else { return nil }
        return DeviceSyncLibraryPreview(status: state.library)
    }
}
