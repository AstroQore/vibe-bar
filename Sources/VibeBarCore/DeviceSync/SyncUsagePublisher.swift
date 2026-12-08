import Foundation

struct SyncUsageReceipt: Sendable {
    let digest: Data
    let acknowledgedAt: Int64
}

struct SyncUsagePublicationState: Sendable {
    let complete: Bool
    let receipts: [String: SyncUsageReceipt]
    let rulesDigest: String?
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
    }

    private let ledger: UsageEventLedger
    private let engine: DeviceSyncEngine
    private let homeDirectory: String
    private let clock: @Sendable () -> Date
    private var running = false
    private var lastInput: Input?
    private var retryAt: Int64 = 0
    private var maintenanceAt: Int64 = 0
    private var deferredHour: Int64?
    private var disabled = false

    public init(ledger: UsageEventLedger, engine: DeviceSyncEngine,
                homeDirectory: String = RealHomeDirectory.path, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.ledger = ledger
        self.engine = engine
        self.homeDirectory = homeDirectory
        self.clock = clock
    }

    func pause() async {
        try? await ledger.stopTrackingSyncHours()
        lastInput = nil
        retryAt = 0
        maintenanceAt = 0
        deferredHour = nil
    }

    func hasPendingPublication() -> Bool { retryAt > 0 }

    func disable() async throws {
        guard !running, !disabled else { return }
        running = true
        defer { running = false }
        try await engine.clearPublishedCollection("usage")
        try await ledger.stopTrackingSyncHours()
        disabled = true
        lastInput = nil
        retryAt = 0
        maintenanceAt = 0
        deferredHour = nil
    }

    public func publish(excludedDirectories: [String] = []) async throws {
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
        let input = Input(revision: revision, hours: changedHours, rules: rules)
        if lastInput == input, now < maintenanceAt, retryAt == 0 || now < retryAt { return }
        let state = try await engine.usagePublicationState()
        let floors = try await ledger.syncDetailFloors()
        let currentHour = now - now % Self.hour
        let retention = currentHour - 400 * Self.day
        var nextExpiry = Int64.max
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
        let begin = currentHour - Int64(UsageEventLedger.defaultDetailDays) * Self.day
        let oldestUnfolded = byHour.keys.lazy.filter { group in
            floors[group.harness.ledgerTool].map { Double(group.hour) >= $0.timeIntervalSince1970 } ?? true
        }.map(\.hour).min()
        let lowerBound = max(retention, min(begin, oldestUnfolded ?? begin))
        let rulesChanged = state.rulesDigest != rules.digest
        if rulesChanged {
            for (group, receipts) in byHour {
                let archived = group.hour < lowerBound ||
                    floors[group.harness.ledgerTool].map { Double(group.hour) < $0.timeIntervalSince1970 } == true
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
        var unchanged: [SyncMutation] = []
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
                    let wire = Self.project(event, timestamp: time,
                                            project: originalProject.flatMap { rules.allows($0) ? $0 : nil })
                    let previousParser = hours[group]?.parser ?? 1
                    hours[group, default: Hour()].parser = max(previousParser, event.parserVersion)
                    let original = wire.setting("project", originalProject.map(SyncJSON.string) ?? .null)
                    hours[group, default: Hour()].events.append((wire, try original.encoded(), originalProject))
                }
            } while cursor != nil

            guard await ledger.localContentRevision() == input.revision else { return }
            let alreadyPublished = byHour.keys.filter { $0.hour >= lower && $0.hour < upper }
            for group in Set(hours.keys).union(alreadyPublished).sorted(by: { $0.prefix < $1.prefix }) {
                try Task.checkCancellation()
                let previous = byHour[group] ?? [:]
                if let floor = floors[group.harness.ledgerTool],
                   Double(group.hour) < floor.timeIntervalSince1970, !previous.isEmpty {
                    continue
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
        guard try await ledger.syncHourRevisions() == changedHours else { return }
        try await flush(&batch, complete: state.complete)
        if !state.complete { try await engine.submit(collection: "usage", changes: []) }
        if !unchanged.isEmpty || state.rulesDigest != rules.digest {
            try await engine.updateLocalUsageProjects(unchanged, rules: state.rulesDigest != rules.digest ? rules.digest : nil)
        }
        lastInput = input
        retryAt = nextRetry
        deferredHour = scheduledHour
        maintenanceAt = nextExpiry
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

    private static func project(_ event: UsageSyncEvent, timestamp: Int64, project: String?) -> SyncJSON {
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
            "cost": event.reportedCostMicros.map(SyncJSON.int) ?? .null, "tier": text(event.serviceTier, limit: 128),
            "status": event.status.map { .string($0.rawValue) } ?? .null, "project": text(project, limit: 4096)
        ])
    }
}
