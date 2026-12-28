import Foundation

struct SyncUsagePublicationState: Sendable {
    let complete: Bool
    let receipts: [String: SyncUsageReceipt]
    let rulesDigest: String?
    let archivePricing: String?
}

/// A single writer incrementally publishes complete UTC hours from the local detail ledger.
public actor SyncUsagePublisher {
    // Even incompressible payloads fit after sealing, base64 and record headers.
    static let partBudget = 600 * 1024
    static let batchBudget = 2 * 1024 * 1024
    private static let envelopeAllowance = 512
    private static let day: Int64 = 86_400
    private static let hour: Int64 = 3600

    private struct Group: Hashable {
        let harness: Harness
        let hour: Int64

        var prefix: String {
            let date = Date(timeIntervalSince1970: Double(hour))
            let text = date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false)
                .timeZone(separator: .omitted).timeSeparator(.colon))
            return "-/\(harness.rawValue)/\(text.prefix(13))/"
        }

        init(harness: Harness, hour: Int64) {
            self.harness = harness
            self.hour = hour
        }

        init?(identifier: String) {
            let parts = identifier.split(separator: "/")
            guard parts.count == 4, parts[0] == "-", let harness = Harness(rawValue: String(parts[1])),
                  let part = Int(parts[3]), part >= 0,
                  let date = try? Date("\(parts[2]):00:00Z", strategy: .iso8601) else { return nil }
            self.init(harness: harness, hour: Int64(date.timeIntervalSince1970))
        }
    }

    private struct Hour {
        var parser = 1
        var events: [(wire: SyncJSON, bytes: Data, originalProject: String?)] = []
    }

    private struct Batch {
        var changes: [SyncMutation] = []
        var size = 0
    }

    private struct Input: Equatable {
        let revision: UInt64
        let hours: [Int64: Int64]
        let rules: DeviceSyncPreferences.ProjectRules
        let pricing: String
        let costRevision: UInt64?
    }

    private let ledger: UsageEventLedger
    private let engine: DeviceSyncEngine
    private let homeDirectory: String
    private let costHistory: CostHistoryStore
    private let clock: @Sendable () -> Date
    private var running = false
    #if DEBUG
    func simulateNativePublication(_ value: Bool) { running = value }
    #endif
    // Scan-cache invalidation does not revoke an acknowledged ledger revision.
    // Reopening a populated ledger also starts at revision zero. Only
    // a completed publication can establish an acknowledgement.
    private var acknowledgedRevision: UInt64?
    private var lastInput: Input?
    private var retryAt: Int64 = 0
    private var maintenanceAt: Int64 = 0
    private var deferredHour: Int64?
    private var disabled = false
    private var pricing: (data: PricingDataSet, revision: String)?
    private var archiveRevision: String?
    private var archiveQueue: [String] = []
    private var archiveRepricing = false
    private var legacyForwarding: LegacyUsageForwarding?

    public init(ledger: UsageEventLedger, engine: DeviceSyncEngine,
                homeDirectory: String = RealHomeDirectory.path, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.ledger = ledger
        self.engine = engine
        self.homeDirectory = homeDirectory
        self.costHistory = homeDirectory == RealHomeDirectory.path ? .shared
            : CostHistoryStore(fileURL: VibeBarLocalStore.baseDirectory(homeDirectory: homeDirectory)
                .appendingPathComponent("cost_history.json"))
        self.clock = clock
    }

#if DEBUG
    /// Rehearse registration, explicit consent and all advancing batches on a
    /// loopback Relay. A pause or the absence of new progress returns the last
    /// acknowledged coverage to the caller.
    public func debugForwardLegacyHistory(ledger: RemoteUsageLedger, workspace: UUID, producer: UUID,
                                          name: String, timeZone: String) async throws -> UsageSummaryInput.Coverage? {
        try await debugConfigureLegacyForwarding(ledger: ledger)
        try await shareLegacyHistory(workspace: workspace, producer: producer, name: name, timeZone: timeZone, enabled: true)
        let subject = UsageSummaryInput.subjectID(workspace: workspace.uuidString, producer: producer.uuidString)
        let id = "v1cov/\(subject)"
        var last: UsageSummaryInput.Coverage?
        while true {
            try await publish()
            let record = try await engine.usageArchivedPart(id)?.payload.flatMap(UsageSummaryInput.coverage)
            guard let record, record != last, record.state == "backfilling",
                  !record.gaps.contains(where: { $0.reason == "storage_limit" }) else { return record }
            last = record
        }
    }

    func debugConfigureLegacyForwarding(ledger: RemoteUsageLedger, partBudget: Int = partBudget,
                                        batchBudget: Int = batchBudget) async throws {
        guard !running else { throw SyncProtocolError("usage_publisher_busy") }
        let reader = LegacyUsageForwarding.Reader(url: ledger.location)
        try await engine.debugEnableLegacyUsage()
        legacyForwarding = .init(ledger: ledger, reader: reader, engine: engine,
                                 partBudget: partBudget, batchBudget: batchBudget)
    }

#endif
    func resumeSummaryForwarding() async throws {
        if let legacyForwarding { try await legacyForwarding.resume() }
    }

    func configureSummaryLedger(_ ledger: RemoteUsageLedger?) {
        // publishLegacyUsage pins its forwarder in a local constant.
        // Replacing the next run's reader does not mutate that forwarder.
        legacyForwarding = ledger.map { ledger in
            .init(ledger: ledger, reader: LegacyUsageForwarding.Reader(url: ledger.location), engine: engine,
                  partBudget: Self.partBudget, batchBudget: Self.batchBudget)
        }
    }

    func shareLegacyHistory(workspace: UUID, producer: UUID, name: String, timeZone: String,
                                 enabled: Bool, restoring withdrawal: String? = nil) async throws {
        guard !running, legacyForwarding != nil else { throw SyncProtocolError("legacy_forwarding_disabled") }
        try await engine.shareLegacyHistory(workspace: workspace, producer: producer,
            name: name, timeZone: timeZone, enabled: enabled, now: Int64(clock().timeIntervalSince1970), restoring: withdrawal)
    }

    #if DEBUG
    func debugLegacyDifferenceReport(producer: UUID) async throws -> SyncJSON? {
        try await legacyForwarding?.differenceReport(producer: producer)
    }

    func debugResumeLegacyForwarding() async throws {
        guard !running, let legacyForwarding else { throw SyncProtocolError("legacy_forwarding_disabled") }
        try await legacyForwarding.resume()
    }
#endif

    func pause() async {
        try? await ledger.stopTrackingSyncHours()
        lastInput = nil
        retryAt = 0
        maintenanceAt = 0
        deferredHour = nil
        archiveRevision = nil
        archiveQueue = []
    }

    func hasPendingPublication() async -> Bool {
        if retryAt > 0 { return true }
        return await hasPendingLegacyBackfill()
    }

    func hasPendingLegacyBackfill() async -> Bool {
        await legacyForwarding?.hasPendingPublication() ?? false
    }

    private func publishLegacyUsage(now: Int64) async throws {
        guard let legacyForwarding, await engine.legacyUsageEnabled else {
            if try await engine.store.hasLegacyUsageJournal() {
                try await LegacyUsageForwarding.retire(engine: engine, now: now)
            }
            return
        }
        do {
            try await legacyForwarding.run(now: now)
        } catch let error as SyncProtocolError where
            ["legacy_part", "legacy_receipt", "legacy_part_receipt", "legacy_coverage",
             "legacy_unconfirmed_coverage", "legacy_journal"].contains(error.code) {
            try await legacyForwarding.isolateDataError(error.code, now: now)
        } catch let error as SyncProtocolError where error.code == "legacy_sharing_changed" {
            // Re-read controls and replace the intact journal with withdrawal.
            try await legacyForwarding.run(now: now)
        } catch is RemoteSyncError {
            try await legacyForwarding.isolateDataError("legacy_ledger", now: now)
        }
    }

    func disable() async throws {
        guard !running, !disabled else { return }
        running = true
        defer { running = false }
        try await engine.clearPublishedCollection("usage")
        acknowledgedRevision = nil
        try await engine.store.clearLegacyUsageJournal()
        try await ledger.stopTrackingSyncHours()
        disabled = true
        lastInput = nil
        retryAt = 0
        maintenanceAt = 0
        deferredHour = nil
    }

    func hasUnpublishedUsage() async -> Bool {
        let revision = await ledger.localContentRevision()
        if let acknowledgedRevision { return revision != acknowledgedRevision }
        if revision != 0 || deferredHour != nil { return true }
        return (try? await ledger.hasStoredPublicationInput()) ?? true
    }

    public func publish(excludedDirectories: [String] = [], localCost: DeviceSyncLocalCost? = nil) async throws {
        do { try await publishPass(excludedDirectories: excludedDirectories, localCost: localCost) }
        catch let error as SyncProtocolError where error.code == "usage_writer_changed" {
            lastInput = nil
            try await publishPass(excludedDirectories: excludedDirectories, localCost: localCost)
        }
    }

    private func publishPass(excludedDirectories: [String], localCost: DeviceSyncLocalCost?) async throws {
        guard !running, !DemoMode.isEnabled else { return }
        running = true
        disabled = false
        defer { running = false }
        let instant = clock().timeIntervalSince1970.rounded(.down)
        guard let now = Int64(exactly: instant), now > 400 * Self.day, now <= 253_402_214_399 else {
            throw SyncProtocolError("usage_clock")
        }
        let rules = DeviceSyncPreferences.ProjectRules(excludedDirectories, homeDirectory: homeDirectory)
        let revision = await ledger.localContentRevision()
        let changedHours = try await ledger.syncHourRevisions()
        let accounting = try await ledger.syncPricingState()
        guard accounting.ready else {
            try await publishLegacyUsage(now: now)
            return
        }
        let rates = PricingResolver.active
        if pricing?.data != rates { pricing = (rates, PricingResolver.activeRevision) }
        let priceRevision = pricing!.revision
        let input = Input(revision: revision, hours: changedHours, rules: rules, pricing: priceRevision,
                          costRevision: localCost?.revision)
        if lastInput == input, now < maintenanceAt, retryAt == 0 || now < retryAt {
            try await publishLegacyUsage(now: now)
            return
        }
        if try await engine.hasBlockingLegacyUsageJournal() {
            try await publishLegacyUsage(now: now)
            if try await engine.hasBlockingLegacyUsageJournal() { return }
        }
        let state = try await engine.usagePublicationState()
        let floors = try await ledger.syncDetailFloors()
        let currentHour = now - now % Self.hour
        let retention = currentHour - 400 * Self.day
        var nextExpiry = currentHour + Self.hour
        var byHour: [Group: [String: SyncUsageReceipt]] = [:]
        var batch = Batch()
        var nextRetry: Int64 = 0
        for (id, receipt) in state.receipts {
            guard let group = Group(identifier: id) else { continue }
            if group.hour < retention {
                if receipt.digest.isEmpty { continue }
                try await append(SyncMutation(identifier: id, payload: nil), size: 0, to: &batch, complete: state.complete)
            } else {
                if !receipt.digest.isEmpty { nextExpiry = min(nextExpiry, group.hour + 400 * Self.day + Self.hour) }
                byHour[group, default: [:]][id] = receipt
            }
        }
        let lowerBound = retention
        let rulesChanged = state.rulesDigest != rules.digest
        if rulesChanged {
            for (group, receipts) in byHour {
                let archived = floors[group.harness.ledgerTool].map { Double(group.hour + Self.hour) <= $0.timeIntervalSince1970 } == true
                guard archived else { continue }
                for (id, receipt) in receipts where !receipt.digest.isEmpty {
                    try Task.checkCancellation()
                    guard let part = try await engine.usageArchivedPart(id),
                          let mutation = Self.restrictProjects(part, using: rules),
                          let payload = mutation.payload else { continue }
                    try await append(mutation, size: payload.encoded().count, to: &batch, complete: state.complete)
                }
            }
        }
        // Reprice archived parts at the owner. Ordinary active-hour updates
        // are tracked by the ledger's cost-sensitive change journal.
        if archiveRevision != priceRevision, state.archivePricing != priceRevision {
            archiveRevision = priceRevision
            archiveRepricing = state.archivePricing != nil
            archiveQueue = byHour.filter { group, _ in
                floors[group.harness.ledgerTool].map { Double(group.hour + Self.hour) <= $0.timeIntervalSince1970 } == true
            }.values.flatMap { $0.keys }.sorted()
        }
        let archiveSlice = rulesChanged ? archiveQueue.prefix(0) : archiveQueue.prefix(48)
        for id in archiveSlice {
            try Task.checkCancellation()
            guard let archived = try await engine.usageArchivedPart(id), let payload = archived.payload,
                  let events = payload["events"]?.items, let group = Group(identifier: id) else { continue }
            let days = try await ledger.syncDayLabels(events.compactMap { $0["t"]?.number })
            let updated = zip(events, days).map { event, day -> SyncJSON in
                var row = event
                if row["source_day"] == nil { row = row.setting("source_day", .string(day)) }
                guard event["cost"]?.number == nil else { return row }
                let old = SyncUsage.estimateCost(event["est"])
                let cost = Self.archivePrice(event, harness: group.harness)
                if event["est"] == nil || (archiveRepricing && old != cost) {
                    row = row.setting("est", SyncUsage.estimate(cost, revision: priceRevision))
                    if row["basis"] == nil { row = row.setting("basis", (event["est"] == nil ? cost : old).map(SyncJSON.int) ?? .null) }
                }
                return row
            }
            guard updated != events else { continue }
            let next = payload.setting("events", .array(updated))
            let projects = Self.restrictProjects(.init(identifier: id, payload: next, originalProjects: archived.originalProjects), using: rules)
            try await append(projects ?? .init(identifier: id, payload: next, originalProjects: archived.originalProjects),
                             size: next.encoded().count, to: &batch, complete: state.complete)
        }
        let fullPass = lastInput == nil || lastInput?.rules != rules || rulesChanged || !state.complete
        let intervals: [Range<Int64>]
        if fullPass {
            intervals = stride(from: lowerBound, through: currentHour, by: Int(Self.day))
                .map { $0..<min($0 + Self.day, currentHour + Self.hour) }
        } else {
            var hours = Set(changedHours.compactMap { hour, count in lastInput?.hours[hour] == count ? nil : hour })
            if let deferredHour, retryAt <= now { hours.insert(deferredHour) }
            intervals = hours.sorted().filter { (lowerBound...currentHour).contains($0) }.map { $0..<($0 + Self.hour) }
        }
        var scheduledHour = retryAt > now ? deferredHour : nil
        if scheduledHour != nil { nextRetry = retryAt }
        if archiveQueue.count > archiveSlice.count { nextRetry = nextRetry == 0 ? now + 5 : min(nextRetry, now + 5) }
        var unchanged: [SyncMutation] = []
        let byUTCDate = Dictionary(grouping: byHour.keys, by: { $0.hour / Self.day })

        for interval in intervals {
            let lower = interval.lowerBound
            let upper = interval.upperBound
            var cursor: UsageRequestCursor?
            var hours: [Group: Hour] = [:]
            repeat {
                let page = try await ledger.usageSyncPage(
                    from: Date(timeIntervalSince1970: Double(lower)), to: Date(timeIntervalSince1970: Double(upper)),
                    after: cursor, pageSize: 1000
                )
                cursor = page.nextCursor
                for event in page.events {
                    let time = Int64(event.date.timeIntervalSince1970)
                    let hour = time - time % Self.hour
                    let group = Group(harness: event.harness, hour: hour)
                    let originalProject = Self.safeProject(event.projectPath)
                    let wire = Self.project(event, timestamp: time, revision: accounting.revision ?? priceRevision,
                                            project: originalProject.flatMap { rules.allows($0) ? $0 : nil })
                    let previousParser = hours[group]?.parser ?? 1
                    hours[group, default: Hour()].parser = max(previousParser, event.parserVersion)
                    let original = wire.setting("project", originalProject.map(SyncJSON.string) ?? .null)
                    hours[group, default: Hour()].events.append((wire, try original.encoded(), originalProject))
                }
            } while cursor != nil

            guard try await ledger.syncPricingState().ready, await ledger.localContentRevision() == input.revision else { return }
            let days = (lower / Self.day)...((upper - 1) / Self.day)
            let alreadyPublished = days.flatMap { byUTCDate[$0] ?? [] }.filter { $0.hour >= lower && $0.hour < upper }
            for group in Set(hours.keys).union(alreadyPublished).sorted(by: { $0.prefix < $1.prefix }) {
                try Task.checkCancellation()
                let previous = byHour[group] ?? [:]
                if let floor = floors[group.harness.ledgerTool],
                   Double(group.hour + Self.hour) <= floor.timeIntervalSince1970, !previous.isEmpty {
                    continue
                }
                // A civil-day floor can cut a UTC hour in half. Keep just
                // the already-folded prefix when regenerating the live suffix.
                if let floor = floors[group.harness.ledgerTool], Double(group.hour) < floor.timeIntervalSince1970 {
                    for id in previous.keys.sorted() where previous[id]?.digest.isEmpty == false {
                        guard let part = try await engine.usageArchivedPart(id), let payload = part.payload else { continue }
                        let visible = Self.restrictProjects(part, using: rules)?.payload ?? payload
                        let rows = visible["events"]?.items ?? []
                        var originals: [Int: String] = [:]
                        for (path, offsets) in part.originalProjects?.dictionary ?? [:] {
                            for offset in offsets.items ?? [] {
                                if let value = offset.number { originals[Int(value)] = path.text }
                            }
                        }
                        for (position, row) in rows.enumerated() {
                            guard let time = row["t"]?.number, Double(time) < floor.timeIntervalSince1970 else { continue }
                            let original = originals[position]
                            let bytes = try row.setting("project", original.map(SyncJSON.string) ?? .null).encoded()
                            hours[group, default: Hour()].events.append((row, bytes, original))
                            let parser = max(Int(payload["parser"]?.number ?? 1), hours[group]?.parser ?? 1)
                            hours[group]?.parser = parser
                        }
                    }
                }
                let parts = Self.parts(for: group, hour: hours[group])
                if !parts.isEmpty { nextExpiry = min(nextExpiry, group.hour + 400 * Self.day + Self.hour) }
                let ids = Set(parts.map(\.identifier))
                let deleted = previous.keys.filter { !ids.contains($0) && previous[$0]?.digest.isEmpty == false }.sorted()
                var changed: [(SyncMutation, Int)] = []
                for part in parts {
                    guard let payload = part.payload else { continue }
                    let bytes = try payload.encoded()
                    if previous[part.identifier]?.digest != SyncCrypto.sha(bytes) {
                        changed.append((part, bytes.count))
                    } else {
                        unchanged.append(SyncMutation(identifier: part.identifier, payload: nil,
                                                      originalProjects: part.originalProjects))
                    }
                }
                guard !changed.isEmpty || !deleted.isEmpty else { continue }
                if state.complete, !rulesChanged, group.hour == currentHour, let last = previous.values.map(\.acknowledgedAt).max(),
                   last + 300 > now {
                    let eligible = min(last + 300, currentHour + Self.hour)
                    nextRetry = nextRetry == 0 ? eligible : min(nextRetry, eligible)
                    scheduledHour = group.hour
                    continue
                }
                // A changed set of parts must stay atomic once the collection is visible.
                let bytes = changed.reduce(0) { $0 + $1.1 + Self.envelopeAllowance } + deleted.count * Self.envelopeAllowance
                let changes = changed.map(\.0) + deleted.map { SyncMutation(identifier: $0, payload: nil) }
                if state.complete, bytes <= Self.batchBudget {
                    if batch.size + bytes > Self.batchBudget { try await flush(&batch, complete: true) }
                    batch.changes += changes
                    batch.size += bytes
                } else if state.complete {
                    // Hide all intermediate part sets until the new hour is complete.
                    try await flush(&batch, complete: true)
                    for (part, size) in changed { try await append(part, size: size, to: &batch, complete: false) }
                    for id in deleted {
                        try await append(SyncMutation(identifier: id, payload: nil), size: 0, to: &batch, complete: false)
                    }
                    try await flush(&batch, complete: true)
                } else {
                    for (part, size) in changed { try await append(part, size: size, to: &batch, complete: false) }
                    for id in deleted {
                        try await append(SyncMutation(identifier: id, payload: nil), size: 0, to: &batch, complete: false)
                    }
                }
            }
        }
        guard try await ledger.syncPricingState().ready, try await ledger.syncHourRevisions() == changedHours else { return }
        let aggregate: [SyncMutation]
        let upgrading = localCost != nil && (state.receipts[SyncCostAuthority.coverageID]?.digest.isEmpty != false
            || state.receipts[SyncTokenAuthority.coverageID]?.digest.isEmpty != false)
        if let localCost {
            let calendar = await ledger.usageCalendar()
            let date = Date(timeIntervalSince1970: Double(now))
            let tokenRecords = try await ledger.syncTokenDayRecords(now: date)
            aggregate = SyncCostAuthority.records(localCost, calendar: calendar, now: date)
                + tokenRecords + [SyncCostAuthority.coverage, SyncTokenAuthority.coverage]
        } else {
            let historyCutoff = await ledger.syncDayLabels([now - Int64(UsageEventLedger.defaultDetailDays) * Self.day])[0]
            let historical = await costHistory.syncDays(before: historyCutoff)
            aggregate = try await ledger.syncLegacyDays(before: retention, fallback: historical, hours: changedHours)
        }
        let active = Set(aggregate.map(\.identifier))
        let aggregateComplete = state.complete && !upgrading
        if upgrading { try await flush(&batch, complete: state.complete) }
        for id in state.receipts.keys.sorted() where (id.hasPrefix("legacy/") || id.hasPrefix(SyncCostAuthority.prefix) || id.hasPrefix(SyncTokenAuthority.prefix))
            && !active.contains(id) && state.receipts[id]?.digest.isEmpty == false {
            try await append(.init(identifier: id, payload: nil), size: 0, to: &batch, complete: aggregateComplete)
        }
        for record in aggregate + [SyncUsage.coverage] {
            guard let payload = record.payload else { continue }
            let bytes = try payload.encoded()
            if state.receipts[record.identifier]?.digest != SyncCrypto.sha(bytes) {
                try await append(record, size: bytes.count, to: &batch, complete: aggregateComplete)
            }
        }
        try await flush(&batch, complete: aggregateComplete)
        archiveQueue.removeFirst(archiveSlice.count)
        if archiveQueue.isEmpty, state.archivePricing != priceRevision {
            try await engine.recordUsageArchivePricing(priceRevision)
        }
        if !aggregateComplete { try await engine.submit(collection: "usage", changes: []) }
        if !unchanged.isEmpty || state.rulesDigest != rules.digest {
            try await engine.updateLocalUsageProjects(unchanged, rules: state.rulesDigest != rules.digest ? rules.digest : nil)
        }
        lastInput = input
        acknowledgedRevision = scheduledHour == nil ? input.revision : nil
        retryAt = nextRetry
        deferredHour = scheduledHour
        maintenanceAt = nextExpiry
        try await publishLegacyUsage(now: now)
    }

    private func append(_ change: SyncMutation, size: Int, to batch: inout Batch, complete: Bool) async throws {
        if batch.size + size + Self.envelopeAllowance > Self.batchBudget { try await flush(&batch, complete: complete) }
        batch.changes.append(change)
        batch.size += size + Self.envelopeAllowance
    }

    private func flush(_ batch: inout Batch, complete: Bool) async throws {
        guard !batch.changes.isEmpty else { return }
        try Task.checkCancellation()
        try await engine.submit(collection: "usage", changes: batch.changes, complete: complete)
        batch = Batch()
    }

    private static func parts(for group: Group, hour: Hour?) -> [SyncMutation] {
        guard let hour, !hour.events.isEmpty else { return [] }
        let prefix = group.prefix
        let isoHour = String(prefix.split(separator: "/")[2]) + ":00:00Z"
        var chunks: [[(wire: SyncJSON, project: String?)]] = [[]]
        var bytes = 512
        for event in hour.events.sorted(by: { $0.bytes.lexicographicallyPrecedes($1.bytes) }) {
            if bytes + event.bytes.count + 1 > partBudget {
                chunks.append([])
                bytes = 512
            }
            chunks[chunks.count - 1].append((event.wire, event.originalProject))
            bytes += event.bytes.count + 1
        }
        return chunks.enumerated().map { part, events in
            let id = prefix + String(part)
            var projects: [SyncJSONKey: [SyncJSON]] = [:]
            for (position, event) in events.enumerated() {
                guard let project = event.project else { continue }
                projects[SyncJSONKey(project), default: []].append(.int(Int64(position)))
            }
            return SyncMutation(identifier: id, payload: .object([
                "schema": .int(1), "kind": .string("usage_hour"), "id": .string(id),
                "harness": .string(group.harness.rawValue), "hour": .string(isoHour),
                "parser": .int(Int64(hour.parser)), "via": .null, "events": .array(events.map(\.wire))
            ]), originalProjects: .object(projects.mapValues(SyncJSON.array)))
        }
    }

    private static func restrictProjects(_ mutation: SyncMutation, using rules: DeviceSyncPreferences.ProjectRules) -> SyncMutation? {
        guard let payload = mutation.payload, var events = payload["events"]?.items else { return nil }
        var changed = false
        for (path, offsets) in mutation.originalProjects?.dictionary ?? [:] {
            let project: SyncJSON = rules.allows(path.text) ? .string(path.text) : .null
            for offset in offsets.items ?? [] {
                guard let number = offset.number, let index = Int(exactly: number), events.indices.contains(index),
                      (events[index]["project"] ?? .null) != project else { continue }
                events[index] = events[index].setting("project", project)
                changed = true
            }
        }
        guard changed else { return nil }
        return SyncMutation(identifier: mutation.identifier, payload: payload.setting("events", .array(events)),
                            originalProjects: mutation.originalProjects)
    }

    private static func safeProject(_ path: String?) -> String? {
        guard let path, path.hasPrefix("/"), path.utf8.count <= 4096,
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        return path
    }

    private static func archivePrice(_ row: SyncJSON, harness: Harness) -> Int64? {
        guard let model = row["m"]?.text, let input = row["in"]?.number,
              let output = row["out"]?.number, let read = row["cr"]?.number,
              let write = row["cw"]?.number, let long = row["cw1h"]?.number else { return nil }
        return UsageEventLedger.syncCostMicros(tool: harness.ledgerTool, model: model, freshInput: input,
            output: output, cacheRead: read, cacheCreation: write, cacheCreation1h: long, serviceTier: row["tier"]?.text)
    }

    private static func project(_ event: UsageSyncEvent, timestamp: Int64, revision: String, project: String?) -> SyncJSON {
        func text(_ value: String?, limit: Int) -> SyncJSON {
            guard let value, !value.isEmpty, value.utf8.count <= limit,
                  !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            else { return .null }
            return .string(value)
        }
        let session = text(event.sessionId, limit: 256)
        let model = text(event.model, limit: 256)
        return .object([
            "id": text(SyncUsage.id(harness: event.harness, native: event.nativeIdentity), limit: 64), "t": .int(timestamp),
            "m": model == .null ? .string("unknown") : model,
            "s": session == .null || session.text?.contains("/") == true ? .string("unknown") : session,
            "in": .int(event.freshInput), "out": .int(event.output), "cr": .int(event.cacheRead),
            "cw": .int(event.cacheCreation), "cw1h": .int(event.cacheCreation1h),
            "cost": event.reportedCostMicros.map(SyncJSON.int) ?? .null,
            "est": event.reportedCostMicros == nil ? SyncUsage.estimate(event.accountedCostMicros, revision: revision) : .null,
            "source_day": .string(event.sourceDay), "tier": text(event.serviceTier, limit: 128),
            "status": event.status.map { .string($0.rawValue) } ?? .null, "project": text(project, limit: 4096)
        ])
    }
}
