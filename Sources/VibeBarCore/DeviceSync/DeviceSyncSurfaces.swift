import Foundation

// What the device sync surfaces outside the setup flow say: the state of each
// kind of data, the one-line summary, which rows are remote, the overview's
// device scope and the library's per-item state. Pure and tested; the views
// only lay these out.

/// How a state reads at a glance. Only what needs the user is orange.
public enum DeviceSyncTone: Sendable, Equatable {
    case good, quiet, active, attention
}

/// "just now" under a minute (or for a clock ahead of this one), else
/// "3 minutes ago".
public enum DeviceSyncWhen {
    public static func text(_ date: Date, now: Date) -> String {
        guard now.timeIntervalSince(date) >= 60 else { return L10n.Settings.DeviceSync.justNow }
        return AppLocale.relativeDateTimeFormatter(unitsStyle: .full).localizedString(for: date, relativeTo: now)
    }
}

// MARK: - What syncs

/// The state of one kind of data, as its row in Settings says it.
public enum DeviceSyncRangeState: Sendable, Equatable {
    case off
    /// On, and nothing has gone either way yet.
    case notYet
    case upToDate
    case sending
    case waiting
    /// Received items that wait on a decision.
    case needsAttention(Int)
    case failed(DeviceSyncFailure)

    public init(_ status: DeviceSyncRangeStatus, isSyncing: Bool) {
        if !status.enabled {
            self = .off
        } else if let error = status.lastError {
            self = .failed(error)
        } else if status.pendingCount > 0 {
            self = .needsAttention(status.pendingCount)
        } else if status.hasPendingPublication {
            self = isSyncing ? .sending : .waiting
        } else if status.lastPublishedAt == nil && status.lastReceivedAt == nil {
            self = .notYet
        } else {
            self = .upToDate
        }
    }

    public var tone: DeviceSyncTone {
        switch self {
        case .off, .notYet: .quiet
        case .upToDate: .good
        case .sending, .waiting: .active
        case .needsAttention, .failed: .attention
        }
    }

    public var label: String {
        switch self {
        case .off: L10n.Common.off
        case .notYet: L10n.Settings.DeviceSync.Range.State.notYet
        case .upToDate: L10n.Settings.DeviceSync.State.current
        case .sending: L10n.Settings.DeviceSync.Range.State.sending
        case .waiting: L10n.Settings.DeviceSync.Range.State.waiting
        case let .needsAttention(count): L10n.Settings.DeviceSync.Range.State.attention(count: count)
        case .failed: L10n.Settings.DeviceSync.Range.State.failed
        }
    }

    /// What happened and what to do, for the states that need a sentence.
    public var detail: String? {
        switch self {
        case let .failed(failure): failure.backgroundMessage
        case .needsAttention: L10n.Settings.DeviceSync.Range.attentionDetail
        default: nil
        }
    }
}

public extension DeviceSyncFailure {
    /// A failure of the sync that runs by itself, which nobody is retrying
    /// by hand: says that it retries, and what the person can do meanwhile.
    var backgroundMessage: String {
        switch self {
        case .relayUnavailable: L10n.Settings.DeviceSync.Range.Error.relay
        case .storage: L10n.Settings.DeviceSync.Range.Error.storage
        case .permissionDenied: L10n.Settings.DeviceSync.Error.permissionDenied
        case .credentialsUnavailable: L10n.Settings.DeviceSync.Error.credentialsUnavailable
        case .disabled: L10n.Settings.DeviceSync.Error.disabled
        default: L10n.Settings.DeviceSync.Range.Error.other
        }
    }
}

/// One row of "What syncs".
public struct DeviceSyncRangeRow: Sendable, Equatable, Identifiable {
    public let range: DeviceSyncRange
    public let state: DeviceSyncRangeState
    public let lastSent: Date?
    public let lastReceived: Date?
    public let bytes: Int64
    public let items: Int?

    public var id: String { range.rawValue }
    public var isEnabled: Bool { state != .off }

    /// The order the page lists them in. Anything registered later follows.
    public static let order: [DeviceSyncRange] = [.usage, .quota, .sessions, .transcripts, .skills, .instructions, .settings]

    public static func rows(_ presentation: DeviceSyncPresentation, isSyncing: Bool) -> [Self] {
        // A question about the shared totals waits on their own row.
        let items = presentation.attentionItems.filter { if case .sharedUsage = $0.destination { false } else { true } }
        let counts = Dictionary(grouping: items, by: \.category).mapValues(\.count)
        let registered = presentation.ranges.keys.filter { !order.contains($0) }.sorted { $0.rawValue < $1.rawValue }
        return (order + registered).compactMap { range in
            guard var status = presentation.ranges[range] else { return nil }
            status.pendingCount = counts[range, default: 0]
            let scope = DeviceSyncLibraryScope.allCases.first { $0.range == range }
            return Self(range: range, state: .init(status, isSyncing: isSyncing),
                        lastSent: status.lastPublishedAt, lastReceived: status.lastReceivedAt,
                        bytes: status.bytes, items: scope.map { presentation.library.scopes[$0]?.itemCount ?? 0 })
        }
    }

    public var title: String { Self.title(range) }

    public static func title(_ range: DeviceSyncRange) -> String {
        switch range {
        case .usage: L10n.Settings.DeviceSync.Range.Usage.title
        case .quota: L10n.Workbench.Usage.Quota.title
        case .sessions: L10n.Workbench.Page.Sessions.title
        case .transcripts: L10n.Settings.DeviceSync.Range.Transcripts.title
        case .skills: L10n.Workbench.Page.Skills.title
        case .instructions: L10n.Settings.DeviceSync.Range.Instructions.title
        case .settings: L10n.Popover.Header.settings
        default: range.rawValue
        }
    }

    /// What it sends, in plain words.
    public var summary: String {
        switch range {
        case .usage: L10n.Settings.DeviceSync.Range.Usage.detail
        case .quota: L10n.Settings.DeviceSync.Range.Quota.detail
        case .sessions: L10n.Settings.DeviceSync.Range.Sessions.detail
        case .transcripts: L10n.Settings.DeviceSync.Range.Transcripts.detail
        case .skills: L10n.Settings.DeviceSync.Range.Skills.detail
        case .instructions: L10n.Settings.DeviceSync.Range.Instructions.detail
        case .settings: L10n.Settings.DeviceSync.Range.Settings.detail
        default: ""
        }
    }

    /// What happened and what to do, for a row whose state needs a sentence.
    public var detail: String? {
        guard case .needsAttention = state else { return state.detail }
        switch range {
        case .skills: return L10n.Settings.DeviceSync.Range.Attention.skills
        case .instructions: return L10n.Settings.DeviceSync.Range.Attention.instructions
        case .settings: return L10n.Settings.DeviceSync.Range.Attention.settings
        default: return state.detail
        }
    }

    /// How often, and what goes each time.
    public func cadence(prepush: Bool) -> String {
        guard range == .transcripts else { return L10n.Settings.DeviceSync.Range.cadence }
        return prepush ? L10n.Settings.DeviceSync.Range.Transcripts.cadencePrepush : L10n.Settings.DeviceSync.Range.Transcripts.cadence
    }

    /// "Sent 3 minutes ago · Received just now · 12 skills · 1.2 MB".
    public func facts(now: Date) -> [String] {
        var facts: [String] = []
        if let lastSent { facts.append(L10n.Settings.DeviceSync.Range.sent(when: DeviceSyncWhen.text(lastSent, now: now))) }
        if let lastReceived {
            facts.append(L10n.Settings.DeviceSync.Range.received(when: DeviceSyncWhen.text(lastReceived, now: now)))
        }
        if let items, items > 0 { facts.append(L10n.Settings.DeviceSync.Range.items(count: items)) }
        if bytes > 0 { facts.append(bytes.formatted(.byteCount(style: .file).locale(AppLocale.current))) }
        return facts
    }
}

// MARK: - Summary

/// The whole of sync in one line: the Settings page's top line, the popover's
/// Devices header and the Workbench's sidebar indicator.
public struct DeviceSyncOverallStatus: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case paused
        case syncing
        case upToDate
        /// Kinds of data with changes not sent yet.
        case waiting(Int)
        /// Items or kinds of data that wait on the person.
        case attention(Int)
        case offline
        case issue(DeviceSyncIssue)
    }

    public let kind: Kind
    public let lastSync: Date?

    public init(kind: Kind, lastSync: Date?) {
        self.kind = kind
        self.lastSync = lastSync
    }

    /// `nil` outside a group: there is nothing to say then.
    public init?(_ presentation: DeviceSyncPresentation, privacyMode: Bool) {
        let stage = DeviceSyncStage(presentation, privacyMode: privacyMode)
        guard stage == .member || stage == .paused else { return nil }
        guard presentation.isMember else { return nil }
        lastSync = presentation.lastSync
        if stage == .paused { kind = .paused; return }
        let states = DeviceSyncRangeRow.rows(presentation, isSyncing: presentation.operation == .syncing).map(\.state)
        let attention = presentation.attentionCount
        let waiting = states.count { $0 == .waiting || $0 == .sending }
        if let issue = DeviceSyncIssue(presentation.status.local), issue != .catchingUp {
            kind = issue == .relayUnreachable ? .offline : .issue(issue)
        } else if attention > 0 {
            kind = .attention(attention)
        } else if presentation.operation == .syncing {
            kind = .syncing
        } else if waiting > 0 {
            kind = .waiting(waiting)
        } else {
            kind = .upToDate
        }
    }

    public var tone: DeviceSyncTone {
        switch kind {
        case .upToDate: .good
        case .syncing, .waiting: .active
        case .paused, .offline: .quiet
        case .attention: .attention
        case let .issue(issue): issue.needsAttention ? .attention : .quiet
        }
    }

    /// Short: the indicator's words.
    public func title(now: Date) -> String {
        switch kind {
        case .paused: L10n.Settings.DeviceSync.Summary.paused
        case .syncing: L10n.Settings.DeviceSync.State.syncing
        case .upToDate:
            lastSync.map { L10n.Settings.DeviceSync.Summary.synced(when: DeviceSyncWhen.text($0, now: now)) }
                ?? L10n.Settings.DeviceSync.State.current
        case let .waiting(count): L10n.Settings.DeviceSync.Summary.waiting(count: count)
        case let .attention(count): L10n.Settings.DeviceSync.Range.State.attention(count: count)
        case .offline: L10n.Settings.DeviceSync.State.offline
        case .issue(.suspended): L10n.Settings.DeviceSync.Summary.paused
        case .issue: L10n.Status.Overview.needsAttention
        }
    }

    /// The second half of the Settings line: when everything last agreed,
    /// or what to do.
    public func detail(now: Date) -> String {
        switch kind {
        case .paused: L10n.Settings.DeviceSync.Paused.detail
        case .attention: L10n.Settings.DeviceSync.Summary.attentionDetail
        case let .issue(issue): issue.detail
        case .offline: L10n.Settings.DeviceSync.Issue.Relay.detail
        case .upToDate: L10n.Settings.DeviceSync.Summary.upToDateDetail
        case .waiting: L10n.Settings.DeviceSync.Summary.waitingDetail
        case .syncing:
            lastSync.map { L10n.Settings.DeviceSync.lastSynced(when: DeviceSyncWhen.text($0, now: now)) }
                ?? L10n.Settings.DeviceSync.neverSynced
        }
    }
}

// MARK: - Remote rows

/// The device mark on a session row: every remote row carries one; a row
/// from this Mac only when the filter shows several devices at once.
public enum DeviceSyncSessionChip: Sendable, Equatable {
    case thisMac
    case device(name: String, platform: DeviceSyncDevice.Platform?)

    public static func chip(for origin: DeviceSyncOrigin?, filter: UsageDeviceSelection,
                            devices: [DeviceSyncDevice]) -> Self? {
        guard let origin, origin.isRemote else {
            if case let .devices(ids) = filter, ids.count > 1 { return .thisMac }
            return nil
        }
        let device = devices.first { $0.id == origin.deviceID }
        let name = device?.name ?? origin.deviceName.flatMap { $0.isEmpty ? nil : $0 }
            ?? L10n.Settings.DeviceSync.unnamedDevice(id: String(origin.deviceID.prefix(4)).uppercased())
        return .device(name: name, platform: device?.platform)
    }

    public var name: String {
        switch self {
        case .thisMac: L10n.Settings.DeviceSync.thisMac
        case let .device(name, _): name
        }
    }
}

/// The conversation of a session from another device, as the pane shows it.
public enum DeviceSyncTranscriptState: Sendable, Equatable {
    case fetching
    case loaded(DeviceSyncTranscript)
    /// Asked; the device has not answered.
    case waiting(peerOffline: Bool)
    case notShared
    case notFound
    case unavailable

    public init(_ result: DeviceSyncTranscriptResult) {
        switch result {
        case let .available(transcript): self = .loaded(transcript)
        case let .requested(offline): self = .waiting(peerOffline: offline)
        case .sharingDisabled: self = .notShared
        case .notFound: self = .notFound
        case .unavailable: self = .unavailable
        }
    }

    /// Worth asking again while the pane is open: the other device is up and
    /// has not answered yet.
    public var asksAgain: Bool { self == .waiting(peerOffline: false) }

    public func title(device: String) -> String? {
        switch self {
        case .loaded: nil
        case .fetching: L10n.Workbench.Sessions.Remote.fetching(device: device)
        case .waiting(false): L10n.Workbench.Sessions.Remote.Waiting.title(device: device)
        case .waiting(true): L10n.Workbench.Sessions.Remote.Offline.title(device: device)
        case .notShared: L10n.Workbench.Sessions.Remote.NotShared.title
        case .notFound: L10n.Workbench.Sessions.Remote.NotFound.title
        case .unavailable: L10n.Workbench.Sessions.Remote.Unavailable.title
        }
    }

    public func detail(device: String) -> String? {
        switch self {
        case .loaded, .fetching: nil
        case .waiting(false): L10n.Workbench.Sessions.Remote.Waiting.detail(device: device)
        case .waiting(true): L10n.Workbench.Sessions.Remote.Offline.detail(device: device)
        case .notShared: L10n.Workbench.Sessions.Remote.NotShared.detail(device: device)
        case .notFound: L10n.Workbench.Sessions.Remote.NotFound.detail(device: device)
        case .unavailable: L10n.Workbench.Sessions.Remote.Unavailable.detail
        }
    }
}

/// Text that came from another device, made safe to lay out: no control or
/// format characters, and bounded.
public enum DeviceSyncRemoteText {
    public static func plain(_ text: String, limit: Int = 8_192) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar == "\n" || scalar == "\t" { scalars.append(scalar); continue }
            guard !CharacterSet.controlCharacters.contains(scalar), scalar.properties.generalCategory != .format else { continue }
            scalars.append(scalar)
        }
        let clean = String(scalars)
        guard clean.count > limit else { return clean }
        return String(clean.prefix(limit)) + "…"
    }
}

// MARK: - Quotas

public extension DeviceSyncQuotaSelection {
    /// The newer reading another device made of this account, if there is one.
    func newerRemote(accountID: String?, localFetchedAt: Date?) -> DeviceSyncQuotaSnapshot? {
        guard let accountID, let remote = preferredRemoteByLocalAccountID[accountID], remote.source.isRemote else { return nil }
        guard let localFetchedAt, localFetchedAt.timeIntervalSince1970 > 0 else { return remote }
        return remote.fetchedAt > localFetchedAt ? remote : nil
    }
}

public enum DeviceSyncQuotaOverlay {
    /// This Mac's buckets with the newer remote reading's figures. Buckets
    /// the other device did not report keep this Mac's.
    public static func buckets(_ local: [QuotaBucket], remote: DeviceSyncQuotaSnapshot?) -> [QuotaBucket] {
        guard let remote else { return local }
        let byID = Dictionary(remote.buckets.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return local.map { bucket in
            guard let theirs = byID[bucket.id], let used = theirs.usedPercent else { return bucket }
            var next = bucket
            next.usedPercent = used
            next.resetAt = theirs.resetAt
            next.notStarted = theirs.notStarted
            next.dropLocalFigures(publishedGroupTitle: theirs.groupTitle)
            return next
        }
    }

    /// "From Office Mac mini, 2 minutes ago".
    public static func note(_ remote: DeviceSyncQuotaSnapshot, devices: [DeviceSyncDevice], now: Date) -> String {
        let name = DeviceSyncSessionChip.chip(for: remote.source, filter: .all, devices: devices)?.name
            ?? L10n.Settings.DeviceSync.unnamedDevice(id: String(remote.source.deviceID.prefix(4)).uppercased())
        return L10n.Settings.DeviceSync.Quota.from(device: name, when: DeviceSyncWhen.text(remote.fetchedAt, now: now))
    }
}

// MARK: - Overview

/// Which devices the popover's cost headline counts.
public enum OverviewDeviceScope: String, Sendable, CaseIterable {
    case allDevices, thisMac
}

/// The devices behind the popover's cost headline. `nil` when there is only
/// this Mac to count, which leaves the overview exactly as it always was.
public struct OverviewDeviceBreakdown: Sendable, Equatable {
    public struct Entry: Sendable, Equatable, Identifiable {
        public let id: String
        public let name: String
        public let isLocal: Bool
        public let platform: DeviceSyncDevice.Platform?
        public let totals: CostTotals
    }

    public let entries: [Entry]
    public let local: CostTotals
    /// Every other device's (and old remote machine's) share, summed.
    public let remote: CostTotals
    public let total: CostTotals

    public let unavailableDevices: Set<String>
    public let unavailablePeriods: Set<CostTimeframe>
    public let groupWaitingForRepublication: Bool
    public let groupUnavailable: Bool
    public var deviceCount: Int { entries.count }

    public init?(_ overview: DeviceSyncCostOverview, devices: [DeviceSyncDevice]) {
        let missing = Set(overview.expiredDeviceDays.keys)
        var cards = overview.byDevice
        for id in missing { cards[id] = .empty }
        guard cards.count > 1 || !missing.isEmpty else { return nil }
        unavailableDevices = missing
        groupWaitingForRepublication = overview.groupWaitingForRepublication
        unavailablePeriods = overview.unavailablePeriods
        groupUnavailable = !overview.expiredDays.isEmpty || overview.unavailableStatus != nil
        let localID = devices.first(where: \.isLocal)?.id
        let localKey = cards.keys.first { $0 == localID || $0 == UsageDeviceSelection.localIdentifier }
        var entries = cards.map { id, totals in
            let device = devices.first { $0.id == id }
            if let writers = overview.linkedWriters[id] {
                let names = writers.map { writer in
                    devices.first { $0.id == writer }?.name
                        ?? L10n.Settings.DeviceSync.unnamedDevice(id: String(writer.prefix(4)).uppercased())
                }
                return Entry(id: id, name: names.joined(separator: " + "), isLocal: false, platform: nil, totals: totals)
            }
            let isLocal = id == localKey
            return Entry(id: id, name: isLocal ? (device?.name ?? L10n.Settings.DeviceSync.thisMac)
                            : device?.name ?? L10n.Settings.DeviceSync.unnamedDevice(id: String(id.prefix(4)).uppercased()),
                         isLocal: isLocal, platform: device?.platform ?? (isLocal ? .mac : nil), totals: totals)
        }
        entries.sort { lhs, rhs in
            if lhs.isLocal != rhs.isLocal { return lhs.isLocal }
            if lhs.totals.last30DaysCostUSD != rhs.totals.last30DaysCostUSD {
                return lhs.totals.last30DaysCostUSD > rhs.totals.last30DaysCostUSD
            }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        if overview.legacyProbes.allTimeCostUSD > 0 || overview.legacyProbes.allTimeTokens > 0 {
            entries.append(Entry(id: "legacy-probes", name: L10n.Settings.DeviceSync.probes, isLocal: false,
                                 platform: .linux, totals: overview.legacyProbes))
        }
        self.entries = entries
        self.local = overview.local ?? localKey.flatMap { overview.byDevice[$0] } ?? .empty
        self.remote = entries.filter { !$0.isLocal }.map(\.totals).reduce(.empty, CostTotals.summing)
        self.total = overview.total
    }

    public func chipTitle(scope: OverviewDeviceScope) -> String {
        scope == .thisMac ? L10n.Settings.DeviceSync.thisMac : L10n.Popover.Overview.Devices.count(count: deviceCount)
    }
}

extension CostTotals {
    /// Two devices' totals together. A peak is the larger of the two: the
    /// days need not coincide, so their sum would be no one's peak.
    static func summing(_ lhs: CostTotals, _ rhs: CostTotals) -> CostTotals {
        CostTotals(allTimeCostUSD: lhs.allTimeCostUSD + rhs.allTimeCostUSD, todayCostUSD: lhs.todayCostUSD + rhs.todayCostUSD,
                   yesterdayCostUSD: lhs.yesterdayCostUSD + rhs.yesterdayCostUSD,
                   last7DaysCostUSD: lhs.last7DaysCostUSD + rhs.last7DaysCostUSD,
                   last30DaysCostUSD: lhs.last30DaysCostUSD + rhs.last30DaysCostUSD,
                   allTimeTokens: lhs.allTimeTokens + rhs.allTimeTokens, todayTokens: lhs.todayTokens + rhs.todayTokens,
                   yesterdayTokens: lhs.yesterdayTokens + rhs.yesterdayTokens,
                   last7DaysTokens: lhs.last7DaysTokens + rhs.last7DaysTokens,
                   last30DaysTokens: lhs.last30DaysTokens + rhs.last30DaysTokens,
                   peakDayCostUSD: max(lhs.peakDayCostUSD, rhs.peakDayCostUSD),
                   peakDayTokens: max(lhs.peakDayTokens, rhs.peakDayTokens))
    }
}

// MARK: - Library

/// What a skill, the instructions or a setting is, sync-wise.
public enum DeviceSyncLibraryChip: Sendable, Equatable {
    case inSync
    /// Only here so far, and sent to the other devices.
    case shared
    case newerHere
    case update(device: String)
    case conflict
    case onlyOn(device: String)
    case removedOn(device: String)
    /// A decision kept this Mac's copy.
    case kept
    case notSynced
    case problem(DeviceSyncLibraryError)

    public var label: String {
        switch self {
        case .inSync: L10n.Settings.DeviceSync.Library.Chip.inSync
        case .shared: L10n.Settings.DeviceSync.Library.Chip.shared
        case .newerHere: L10n.Settings.DeviceSync.Library.Chip.newerHere
        case let .update(device): L10n.Settings.DeviceSync.Library.Chip.update(device: device)
        case .conflict: L10n.Settings.DeviceSync.Library.Chip.conflict
        case let .onlyOn(device): L10n.Settings.DeviceSync.Library.Chip.onlyOn(device: device)
        case let .removedOn(device): L10n.Settings.DeviceSync.Library.Chip.removedOn(device: device)
        case .kept: L10n.Settings.DeviceSync.Library.Chip.kept
        case .notSynced: L10n.Settings.DeviceSync.Library.Chip.notSynced
        case .problem: L10n.Settings.DeviceSync.Library.Chip.problem
        }
    }

    public var tone: DeviceSyncTone {
        switch self {
        case .inSync, .shared, .newerHere: .good
        case .kept, .notSynced: .quiet
        case .update, .onlyOn: .active
        case .conflict, .removedOn, .problem: .attention
        }
    }

    /// Whether the chip waits on the person.
    public var isPending: Bool {
        switch self {
        case .update, .conflict, .onlyOn, .removedOn: true
        default: false
        }
    }
}

/// One thing the person can do about a library item.
public enum DeviceSyncLibraryChoice: Sendable, Equatable, Hashable {
    case install, useTheirs, keepMine, keepBoth, removeLocal, keepLocalCopy, stopSyncing, startSyncing, notNow

    public var title: String {
        switch self {
        case .install: L10n.Workbench.Skills.install
        case .useTheirs: L10n.Settings.DeviceSync.Library.Choice.useTheirs
        case .keepMine: L10n.Settings.DeviceSync.Library.Choice.keepMine
        case .keepBoth: L10n.Workbench.Skills.Tidy.keepBoth
        case .removeLocal: L10n.Settings.DeviceSync.Library.Choice.removeLocal
        case .keepLocalCopy: L10n.Settings.DeviceSync.Library.Choice.keepLocalCopy
        case .stopSyncing: L10n.Settings.DeviceSync.Range.Off.confirm
        case .startSyncing: L10n.Settings.DeviceSync.Library.Choice.startSyncing
        case .notNow: L10n.Settings.DeviceSync.Library.Choice.notNow
        }
    }
}

/// A library item with its chip and what can be done, resolved once per
/// status change.
public struct DeviceSyncLibraryEntry: Sendable, Equatable, Identifiable {
    public let item: DeviceSyncLibraryItemID
    public let chip: DeviceSyncLibraryChip
    public let choices: [DeviceSyncLibraryChoice]
    /// The version a choice takes, and the device it is from.
    public let candidate: DeviceSyncLibraryCandidate?
    public let deviceName: String?
    public let localHash: String?
    public let remoteHashes: Set<String>
    public let notice: DeviceSyncLibraryNotice?
    public let localModifiedAt: Date?
    public let conflictExplanation: String?
    public let unrelatedDeviceIDs: Set<String>
    private let removeLocalAction: DeviceSyncLibraryAction?
    private let keepLocalCopyAction: DeviceSyncLibraryAction?

    public var id: DeviceSyncLibraryItemID { item }

    /// `source` is `nil` for a local skill the library does not list, which
    /// is then not synced; `excluded` marks the ones the person took out.
    public init(item: DeviceSyncLibraryItemID, source: DeviceSyncLibraryItem?, excluded: Bool, names: [String: String]) {
        self.item = item
        localHash = source?.localHash
        notice = source?.notice
        localModifiedAt = source?.localModifiedAt
        unrelatedDeviceIDs = source?.unrelatedDeviceIDs ?? []
        remoteHashes = Set(source?.candidates.map(\.selection.hash) ?? [])
        let candidate = source?.candidates.first(where: \.isLeading) ?? source?.candidates.first
        self.candidate = candidate
        let name = candidate.map { names[$0.selection.deviceID] ?? Self.unnamed($0.selection.deviceID) }
        deviceName = name
        let isSkill = item.scope == .skills
        let removalActions = excluded ? nil : source?.removalActions
        removeLocalAction = removalActions?.remove
        keepLocalCopyAction = removalActions?.keep
        if !excluded, source?.relation == .conflict, let candidate, let name {
            if unrelatedDeviceIDs.contains(candidate.selection.deviceID) {
                conflictExplanation = L10n.Settings.DeviceSync.Attention.Problem.neverMatched(devices: name)
            } else if isSkill {
                conflictExplanation = L10n.Settings.DeviceSync.Library.Explain.conflict(device: name)
            } else {
                conflictExplanation = nil
            }
        } else {
            conflictExplanation = nil
        }
        guard let source, !excluded else {
            chip = .notSynced
            choices = excluded ? [.startSyncing] : []
            return
        }
        if source.notice != nil {
            chip = .notSynced
            choices = []
            return
        }
        if let issue = source.issue {
            chip = .problem(issue)
            choices = isSkill ? [.stopSyncing] : []
            return
        }
        if removalActions != nil, let remover = source.removedBy.sorted().first {
            chip = .removedOn(device: names[remover] ?? Self.unnamed(remover))
            choices = [.removeLocal, .keepLocalCopy, .stopSyncing]
            return
        }
        if source.dismissed {
            chip = .kept
            choices = isSkill ? [.useTheirs, .stopSyncing] : [.useTheirs]
            return
        }
        let stop: [DeviceSyncLibraryChoice] = isSkill ? [.stopSyncing] : []
        switch source.relation {
        case .same:
            chip = .inSync
            choices = stop
        case .localOnly:
            chip = .shared
            choices = stop
        case .localAhead:
            chip = .newerHere
            choices = stop
        case .remoteAhead:
            chip = .update(device: name ?? "")
            choices = [.useTheirs, .keepMine] + stop
        case .remoteOnly:
            chip = .onlyOn(device: name ?? "")
            choices = isSkill ? [.install, .notNow] : [.useTheirs, .notNow]
        case .conflict:
            chip = .conflict
            choices = [.useTheirs, .keepMine] + (isSkill ? [.keepBoth] : []) + stop
        }
    }

    private static func unnamed(_ id: String) -> String {
        L10n.Settings.DeviceSync.unnamedDevice(id: String(id.prefix(4)).uppercased())
    }

    /// The action Core takes for a choice, or `nil` when the entry has no
    /// version to take it from.
    public func action(_ choice: DeviceSyncLibraryChoice) -> DeviceSyncLibraryAction? {
        switch choice {
        case .install:
            return candidate.map { .confirmInstall($0.selection) }
        case .useTheirs:
            return candidate.map { .adopt($0.selection, expectedLocalHash: localHash) }
        case .keepMine:
            return remoteHashes.isEmpty ? nil : .keepLocal(item, expectedHash: localHash, remoteHashes: remoteHashes)
        case .notNow:
            return remoteHashes.isEmpty ? nil : .deferInstall(item, remoteHashes: remoteHashes)
        case .keepBoth:
            return candidate.map { .keepBoth($0.selection) }
        case .removeLocal:
            return removeLocalAction
        case .keepLocalCopy:
            return keepLocalCopyAction
        case .stopSyncing, .startSyncing:
            guard case let .skill(name) = item else { return nil }
            return .excludeSkill(name, choice == .stopSyncing)
        }
    }

    /// File differences in the peer's version relative to this Mac.
    public var fileSummary: String? { candidate?.files?.summary }

    /// Every entry of one scope, keyed for the page that lists them.
    public static func skills(_ status: DeviceSyncLibraryStatus, names: [String: String]) -> [String: Self] {
        guard let scope = status.scopes[.skills], scope.enabled else { return [:] }
        var entries: [String: Self] = [:]
        for item in scope.items {
            guard case let .skill(name) = item.id else { continue }
            entries[name] = Self(item: item.id, source: item, excluded: scope.excludedSkills.contains(name), names: names)
        }
        for name in scope.excludedSkills where entries[name] == nil {
            entries[name] = Self(item: .skill(name), source: nil, excluded: true, names: names)
        }
        return entries
    }
}

public extension DeviceSyncDevice {
    /// Names by device id, for the surfaces that name a source.
    static func names(_ devices: [Self]) -> [String: String] {
        Dictionary(devices.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
    }
}

/// One instruction section's choice in a conflict, with what the result holds.
public struct DeviceSyncSectionResolution: Sendable, Equatable {
    public let conflicts: [DeviceSyncLibrarySectionConflict]
    public var choices: [String: DeviceSyncLibrarySectionChoice]

    public init(conflicts: [DeviceSyncLibrarySectionConflict], choices: [String: DeviceSyncLibrarySectionChoice]) {
        self.conflicts = conflicts
        self.choices = choices.filter { key, _ in conflicts.contains { $0.id == key } }
    }

    public var isComplete: Bool { conflicts.allSatisfy { choices[$0.id] != nil } }
    public var remaining: Int { conflicts.count { choices[$0.id] == nil } }

    /// The section's text as the file will hold it; `nil` when the chosen
    /// side deleted the section, or nothing is chosen yet.
    public func result(_ conflict: DeviceSyncLibrarySectionConflict) -> String?? {
        switch choices[conflict.id] {
        case .local: .some(conflict.local)
        case .remote: .some(conflict.remote)
        case nil: .none
        }
    }

    public func title(_ conflict: DeviceSyncLibrarySectionConflict) -> String {
        conflict.title.map { DeviceSyncRemoteText.plain($0, limit: 160) } ?? L10n.Settings.DeviceSync.Library.Instructions.untitled
    }
}

// MARK: - Activity

/// One line of the activity list.
public struct DeviceSyncActivityRow: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let time: Date
    public let item: DeviceSyncLibraryItemID
    public let title: String
    public let detail: String
    public let canUndo: Bool
    public let undone: Bool

    public static func rows(_ status: DeviceSyncLibraryStatus, names: [String: String]) -> [Self] {
        // Only the newest change that is still in place can be undone.
        let undoable = status.canUndo ? status.activities.first(where: { !$0.undone })?.id : nil
        return status.activities.map { activity in
            let device = names[activity.sourceDeviceID]
                ?? L10n.Settings.DeviceSync.unnamedDevice(id: String(activity.sourceDeviceID.prefix(4)).uppercased())
            return Self(id: activity.id, time: activity.time, item: activity.item, title: itemName(activity.item),
                        detail: detail(activity.action, device: device, automatic: activity.automatic),
                        canUndo: activity.id == undoable, undone: activity.undone)
        }
    }

    public static func itemName(_ item: DeviceSyncLibraryItemID) -> String {
        switch item {
        case let .skill(name): name
        case .instructions: "AGENTS.md"
        case let .setting(key): DeviceSyncSettingName.title(key)
        }
    }

    private static func detail(_ action: DeviceSyncLibraryActivity.Action, device: String, automatic: Bool) -> String {
        switch action {
        case .install: L10n.Settings.DeviceSync.Activity.installed(device: device)
        case .update: automatic ? L10n.Settings.DeviceSync.Activity.updatedAutomatically(device: device)
            : L10n.Settings.DeviceSync.Activity.updated(device: device)
        case .adopt: L10n.Settings.DeviceSync.Activity.adopted(device: device)
        case .keepBoth: L10n.Settings.DeviceSync.Activity.keptBoth(device: device)
        case .merge: L10n.Settings.DeviceSync.Activity.merged(device: device)
        }
    }
}

/// The settings that travel, by the name the Settings page gives them.
public enum DeviceSyncSettingName {
    public static func title(_ setting: DeviceSyncLibrarySetting) -> String {
        switch setting {
        case .language: L10n.Settings.Language.title
        case .displayMode: L10n.Settings.DeviceSync.Setting.displayMode
        case .popoverDensity: L10n.Settings.DeviceSync.Setting.density
        case .menuBarTextEnabled: L10n.Settings.DeviceSync.Setting.menuBarText
        case .skillsShowBuiltIn: L10n.Workbench.Skills.filterBuiltIn
        case .menuBarColorBasis: L10n.Platform.Macos.MenuBar.percentColor
        }
    }
}
