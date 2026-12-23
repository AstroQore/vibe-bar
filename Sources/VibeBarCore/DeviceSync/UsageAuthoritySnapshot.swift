import Foundation
import SQLite3

/// Local, verified inputs for one projector run. The input heads are
/// directly usable as the manifest's watermarks (§ 4.4).
package struct UsageAuthoritySnapshot: Sendable {
    package let roster: SyncRosterPin
    package let inputs: [SyncUsageSummary.InputHead]
    /// Configuration and day rows are small enough to return up front.
    /// Request detail and forwarded facts stay in the pinned SQLite view.
    package let metadata: UsageSummaryInput
    package let controls: SyncViewer.UsageSummaryControls
    package let facts: UsageAuthorityFactReader

    /// The stage 2 calculator, fixtures and reference reconciler still use
    /// array-backed input. Materialise only when invoking that interface.
    package func materialize() async throws -> UsageSummaryInput {
        try await facts.materialize(metadata, heads: inputs)
    }

    /// Release the read transaction promptly so the WAL can checkpoint.
    package func close() async {
        await facts.close()
    }
}

package actor UsageAuthorityFactReader {
    private var database: SyncDatabase?
    private static let pageSize: Int64 = 512

    fileprivate init(url: URL, owners: Set<String>) throws {
        let db = try SyncDatabase(url: url, flags: SQLITE_OPEN_READONLY)
        try db.exec("BEGIN")
        // BEGIN alone doesn't capture the WAL snapshot.
        _ = try db.all("SELECT 1 FROM streams LIMIT 1")
        database = db
        self.owners = owners
    }

    fileprivate func close() { database = nil }

    private func db() throws -> SyncDatabase {
        guard let database else { throw SyncStoreError.disabled }
        return database
    }

    package struct EventCursor: Sendable {
        fileprivate let key: Data
        fileprivate let row: Int64
    }

    package struct EventPage: Sendable {
        package let events: [UsageSummaryInput.Event]
        package let next: EventCursor?
    }

    /// Pass the previous page's cursor to continue within this owner's
    /// immutable snapshot. The cursor is meaningful only to this reader.
    package func eventPage(owner: String, after cursor: EventCursor? = nil) throws -> EventPage {
        guard owners.contains(owner) else { return .init(events: [], next: nil) }
        return try Self.readEventPage(db(), owner: owner, cursor: cursor)
    }

    /// Resolve only raw rows. The calculator decides winners for this
    /// snapshot rather than consuming the old dashboard's winner flag.
    private static func readEventPage(_ db: SyncDatabase, owner: String, cursor: EventCursor?) throws -> EventPage {
        var events: [UsageSummaryInput.Event] = []
        var last: EventCursor?
        let resume = cursor.map { [.bytes($0.key), .int($0.row)] as [SyncDatabase.Value] } ?? []
        let predicate = cursor == nil ? "" : "AND (record_key,id)>(?,?)"
        try db.rows("""
            SELECT id,record_key,wire_id,position,parser,via,native_id,tool,harness,ts,model,status,
                   fresh_input,output,cache_read,cache_creation,cache_1h,reported_cost,basis_cost,source_day,service_tier,
                   hex(record_key)
            FROM usage_remote_events WHERE device=? \(predicate) ORDER BY record_key,id LIMIT ?
            """, [.text(owner)] + resume + [.int(pageSize)]) { row in
                try Task.checkCancellation()
                guard let rowID = row[0].int, let key = row[1].bytes, let id = row[2].text, let position = row[3].int,
                      let parser = row[4].int, let tool = row[7].text.flatMap(ToolType.init(rawValue:)),
                      let harness = row[8].text, let t = row[9].int, let model = row[10].text,
                      let fresh = row[12].int, let output = row[13].int, let read = row[14].int,
                      let creation = row[15].int, let long = row[16].int, let keyText = row[21].text else {
                    throw SyncProtocolError("usage_index_row")
                }
                last = .init(key: key, row: rowID)
                events.append(.init(owner: owner, wireID: id, recordKey: keyText, position: position, parser: parser,
                    via: row[5].text, nativeID: row[6].text, tool: tool, harness: harness, t: t, model: model,
                    status: row[11].text, freshInput: fresh, output: output, cacheRead: read, cacheCreation: creation,
                    cache1h: long, reportedCost: row[17].int, basisCost: row[18].int,
                    sourceDay: row[19].text, tier: row[20].text))
            }
        return .init(events: events, next: Int64(events.count) == pageSize ? last : nil)
    }

    package struct LegacyCursor: Sendable {
        fileprivate let lid: String
        fileprivate let key: Data
    }

    package struct LegacyPage: Sendable {
        package let facts: [UsageSummaryInput.LegacyFact]
        package let next: LegacyCursor?
    }

    package func legacyPage(owner: String, subject: String, via: String, after cursor: LegacyCursor? = nil)
        throws -> LegacyPage {
        guard owners.contains(owner) else { return .init(facts: [], next: nil) }
        return try Self.readLegacyPage(db(), owner: owner, subject: subject, via: via, cursor: cursor)
    }

    private static func readLegacyPage(_ db: SyncDatabase, owner: String, subject: String, via: String,
                                       cursor: LegacyCursor?) throws -> LegacyPage {
        let resume = cursor.map { [.text($0.lid), .bytes($0.key)] as [SyncDatabase.Value] } ?? []
        let predicate = cursor == nil ? "" : "AND (lid,record_key)>(?,?)"
        var facts: [UsageSummaryInput.LegacyFact] = []
        var last: LegacyCursor?
        try db.rows("""
            SELECT tool,hour,fact,lid,record_key FROM usage_legacy_facts
            WHERE owner=? AND subject=? AND via=? \(predicate)
            ORDER BY lid,record_key LIMIT ?
            """, [.text(owner), .text(subject), .text(via)] + resume + [.int(pageSize)]) { row in
                try Task.checkCancellation()
                guard let fact = try SyncStore.decodeIndexedLegacyFact(row),
                      let lid = row[3].text, let key = row[4].bytes else {
                    throw SyncProtocolError("usage_legacy_index_row")
                }
                facts.append(fact)
                last = .init(lid: lid, key: key)
            }
        return .init(facts: facts, next: Int64(facts.count) == pageSize ? last : nil)
    }

    fileprivate func materialize(_ metadata: UsageSummaryInput, heads: [SyncUsageSummary.InputHead])
        throws -> UsageSummaryInput {
        let db = try db()
        var input = metadata
        for head in heads {
            var events: [UsageSummaryInput.Event] = []
            var cursor: EventCursor?
            repeat {
                try Task.checkCancellation()
                let page = try Self.readEventPage(db, owner: head.owner, cursor: cursor)
                events.append(contentsOf: page.events)
                cursor = page.next
            } while cursor != nil
            if input.full[head.owner] != nil {
                input.full[head.owner]?.events = events
                input.trusted += try SyncStore.loadTrustedLegacyIndex(db, owner: head.owner, before: head.number)
            } else {
                input.writerEvents[head.owner] = events
            }
        }
        for index in input.legacyFeeds.indices {
            let feed = input.legacyFeeds[index]
            var cursor: LegacyCursor?
            repeat {
                try Task.checkCancellation()
                let page = try Self.readLegacyPage(db, owner: feed.importer, subject: feed.subject, via: feed.via, cursor: cursor)
                input.legacyFeeds[index].facts.append(contentsOf: page.facts)
                cursor = page.next
            } while cursor != nil
        }
        return input
    }

    private let owners: Set<String>
}

extension DeviceSyncEngine {
    /// An explicit read for a future projector. No settings or runtime
    /// schedules this method in stage 4A. If the Mac's existing indexes have
    /// yet to catch up, no publishable snapshot is returned.
    package nonisolated func usageAuthoritySnapshot(
        now: Int64, pricing: UsageSummaryInput.Pricing, scope: UsageSummaryInput.Scope = .group,
        reference: UsageSummaryInput.Reference? = nil, term: UsageSummaryInput.Term? = nil,
        observedWithdrawals: [String: String] = [:],
        afterControls: (@Sendable () async throws -> Void)? = nil
    ) async throws -> UsageAuthoritySnapshot? {
        guard !(await isDisabled()), let context = await context,
              context.configuration.phase == .member, let pin = context.pin, let roster = pin.latest,
              roster.devices[context.device]?.kind == .full,
              roster.devices[context.device]?.active == true else { return nil }
        let reader = SyncViewer(engine: self)
        func mark() async throws -> SyncStore.UsageSummaryReadMark? {
            guard !(await isDisabled()), let current = await self.context,
                  current.workspace == context.workspace, current.device == context.device,
                  current.pin?.latest?.hash == roster.hash else { return nil }
            return try await store.usageSummaryReadMark()
        }
        // A nil index read can mean the mark changed within this attempt.
        // Keep it as a scan value so the viewer's retry checks the mark again.
        let result: UsageAuthoritySnapshot?? = try await SyncViewer.consistent(requireStable: true, mark: mark) {
            guard let stamp = try await mark() else { return nil }
            let previous = try await store.lastAcceptedUsageSummary()
            guard let controls = try await reader.usageSummaryControls(pin: pin, mark: stamp, previous: previous) else {
                return .some(nil)
            }
            try await afterControls?()
            // The adopted state pins previously applied revisions (§ 13.3).
            // Frozen rows and inheritance are supplied by the caller for its term.
            let applied = reference ?? .init(states: previous?.states.compactMap { try? SyncUsageSummary.state($0) } ?? [])
            let input = UsageSummaryInput(now: now, scope: scope, pricing: pricing, subjects: controls.revisions,
                handoffs: controls.handoffs, validClaims: controls.authority.validClaims, reference: applied, term: term,
                unavailableSummaryOwners: controls.unavailableSummaryOwners, observedWithdrawals: observedWithdrawals)
            return .some(try await store.readAuthorityIndex(pin: pin, roster: roster, mark: stamp,
                                                            controls: controls, input: input))
        }
        return result ?? nil
    }
}

extension SyncStore {
    fileprivate func readAuthorityIndex(pin: SyncRosterPin, roster: SyncRoster, mark: UsageSummaryReadMark,
                                        controls: SyncViewer.UsageSummaryControls,
                                        input: UsageSummaryInput) throws -> UsageAuthoritySnapshot? {
        guard try usageSummaryReadMark() == mark else { return nil }
        let db = try db()
        let usageOwners = Set(controls.usageOwners)
        var input = input
        var heads: [SyncUsageSummary.InputHead] = []
        for owner in roster.devices.keys.sorted() {
            try Task.checkCancellation()
            guard let entry = roster.devices[owner], entry.kind == .full || entry.isWriter else { continue }
            let deviceHead = try mark.visibleDevice[owner].map { try SyncHead(SyncJSON.parse($0)) }
            let deviceVerified = deviceHead != nil && (entry.active || deviceHead?.checkpoint == entry.last?["device"])
            let device = deviceVerified ? try visible(owner: owner, collection: "device").first : nil
            let marker: UsageSummaryInput.Marker?
            if let via = device?["replaces"]?["via"]?.text, let hour = device?["replaces"]?["hour"]?.text,
               let timestamp = UsageSummaryInput.hourValue(hour) {
                marker = .init(via: via, hour: timestamp)
            } else {
                marker = nil
            }
            input.devices.append(.init(id: owner, kind: entry.kind == .full ? .full : .writer, revoked: !entry.active,
                unavailable: controls.unavailableUsageOwners.contains(owner), deviceHeadVerified: deviceVerified,
                marker: marker, timeZone: device?["time_zone"]?.text, name: device?["name"]?.text))
            guard usageOwners.contains(owner), !controls.omittable.contains(owner),
                  let bytes = mark.visibleUsage[owner] else { continue }
            let head = try SyncHead(SyncJSON.parse(bytes))
            let binding: [SyncDatabase.Value] = [.text(owner)]
            let indexed = try db.all("SELECT head FROM usage_index_heads WHERE owner=?", binding).first?.first?.int
            let legacy = try db.all("""
                SELECT head FROM usage_legacy_index_heads WHERE owner=? AND collection='usage'
                """, binding).first?.first?.int
            guard indexed == head.number, entry.kind != .full || legacy == head.number else { return nil }
            heads.append(.init(owner: owner, checkpoint: head.checkpoint))

            if entry.kind == .full {
                input.full[owner] = try Self.authorityDayRows(db, owner: owner)
                input.legacyFeeds += try Self.authorityLegacyCoverage(db, owner: owner, head: head)
            }
        }
        let facts = try UsageAuthorityFactReader(url: databaseURL, owners: Set(heads.map(\.owner)))
        return .init(roster: pin, inputs: heads, metadata: input, controls: controls, facts: facts)
    }

    private static func authorityDayRows(_ db: SyncDatabase, owner: String) throws -> UsageSummaryInput.Full {
        let binding: [SyncDatabase.Value] = [.text(owner)]
        var full = try UsageSummaryInput.Full(
            costCoverage: !db.all("SELECT 1 FROM usage_cost_coverage WHERE device=?", binding).isEmpty,
            tokenCoverage: !db.all("SELECT 1 FROM usage_token_coverage WHERE device=?", binding).isEmpty)
        try db.rows("SELECT tool,day,account,early,tokens,micros,models FROM usage_cost_days WHERE device=?", binding) { row in
            try Task.checkCancellation()
            guard let tool = row[0].text.flatMap(ToolType.init(rawValue:)), let day = row[1].text,
                  let account = row[2].text, let tokens = row[4].int, let micros = row[5].int else {
                throw SyncProtocolError("usage_index_row")
            }
            let models = try row[6].bytes.flatMap { try SyncJSON.parse($0).items } ?? []
            full.costDays.append(.init(tool: tool, day: day, account: account, early: row[3].int == 1,
                tokens: tokens, micros: micros, models: models.compactMap { value in
                    guard let fields = value.items, fields.count == 3, let name = fields[0].text,
                          let tokens = fields[1].number, let micros = fields[2].number else { return nil }
                    return .init(name: name, tokens: tokens, micros: micros)
                }))
        }
        try db.rows("""
            SELECT d.tool,d.day,d.early,d.tokens,c.previous_utc,c.next_utc FROM usage_token_days d
            LEFT JOIN usage_cursor_utc c ON c.device=d.device AND c.record_key=d.record_key WHERE d.device=?
            """, binding) { row in
                try Task.checkCancellation()
                guard let tool = row[0].text.flatMap(ToolType.init(rawValue:)), let day = row[1].text,
                      let tokens = row[3].int else { throw SyncProtocolError("usage_index_row") }
                full.tokenDays.append(.init(tool: tool, day: day, early: row[2].int == 1, tokens: tokens,
                                           previousUTC: row[4].int ?? 0, nextUTC: row[5].int ?? 0))
            }
        return full
    }
}
