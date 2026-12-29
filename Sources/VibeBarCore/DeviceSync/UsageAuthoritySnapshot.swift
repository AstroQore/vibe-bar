import CryptoKit
import Foundation
import SQLite3

package enum UsageAuthoritySnapshotError: Error, Equatable, Sendable {
    case closed, notMember, changing, missingAcceptedState
    case invalidTrustedHistory(owner: String, subject: String)
    case indexBehind(owner: String, collection: String)
    case revokedOwnerNotDrained(owner: String, collection: String)
}

struct UsageAuthorityLocalEvidence: Equatable, Sendable, Codable {
    let usageGeneration: String?
    let legacyGeneration: String?
    let retentionStart: Int64?
    let devices: [String: Device]

    struct Device: Equatable, Sendable, Codable {
        let verified: Bool
        let name: String?
        let timeZone: String?
        let marker: UsageSummaryInput.Marker?
    }
}

/// A catalogue of the captured inputs. Only materialization produces a
/// calculator input containing request detail and legacy facts.
package struct UsageAuthorityMetadata: Sendable {
    package let devices: [UsageSummaryInput.Device]
    package let full: [String: UsageSummaryInput.Full]
    package let legacyFeeds: [UsageSummaryInput.LegacyFeed]
    package let retentionStart: Int64?
    fileprivate let reference: UsageSummaryInput.Reference
    fileprivate let term: UsageSummaryInput.Term?
    fileprivate let now: Int64
    fileprivate let scope: UsageSummaryInput.Scope
    fileprivate let pricing: UsageSummaryInput.Pricing
    fileprivate let closedGrants: Set<String>

    func input(controls: SyncViewer.UsageSummaryControls) -> UsageSummaryInput {
        var input = UsageSummaryInput(now: now, scope: scope, pricing: pricing, devices: devices, full: full,
            legacyFeeds: legacyFeeds, subjects: controls.revisions, handoffs: controls.handoffs,
            validClaims: controls.authority.validClaims, reference: reference, term: term,
            unavailableSummaryOwners: controls.unavailableSummaryOwners)
        input.consents = controls.consents
        input.bindingReceipts = controls.bindingReceipts
        input.closedGrants = closedGrants
        return input
    }
}

/// Local, verified inputs for one projector run. The input heads are
/// directly usable as the manifest's watermarks (§ 4.4).
package struct UsageAuthoritySnapshot: Sendable {
    package let roster: SyncRosterPin
    package let inputs: [SyncUsageSummary.InputHead]
    /// Configuration and day rows are small enough to return up front.
    /// Request detail and forwarded facts stay in the pinned SQLite view.
    package let metadata: UsageAuthorityMetadata
    package let controls: SyncViewer.UsageSummaryControls
    package let facts: UsageAuthorityFactReader
    let mark: SyncStore.UsageSummaryReadMark
    let lastAccepted: SyncUsageSummary.PublishedResult?
    let previouslyAdopted: Bool
    let localEvidence: UsageAuthorityLocalEvidence
    let delta: SyncJSON?

    /// The stage 2 calculator, fixtures and reference reconciler still use
    /// array-backed input. Materialise only when invoking that interface.
    package func materialize() async throws -> UsageSummaryInput {
        try await facts.materialize(metadata.input(controls: controls), heads: inputs)
    }

    func streamingInput() async throws -> UsageSummaryInput {
        try await facts.materialize(metadata.input(controls: controls), heads: inputs, streaming: true)
    }

    /// Release the read transaction promptly so the WAL can checkpoint.
    package func close() async {
        await facts.close()
    }
}

package actor UsageAuthorityFactReader {
    fileprivate let connection: SyncUsageReadConnection
    private static let pageSize: Int64 = 512

    // A terminal incomplete head never authorizes event or day reads.
    // Only older verified history is eligible, under a still-open grant.
    private let retiredBefore: [String: Int64]

    init(connection: SyncUsageReadConnection, owners: Set<String>, retiredBefore: [String: Int64] = [:]) {
        self.retiredBefore = retiredBefore
        self.connection = connection
        self.owners = owners
    }

    fileprivate func close() { connection.close() }

    func usageSummaryCandidate(viewer: SyncViewer, authority: SyncUsageSummary.Authority) async throws
        -> SyncUsageSummary.PublishedResult? {
        try await viewer.usageSummaryCandidate(authority: authority, connection: connection)
    }

    func hasUsageSummaryParts(owner: String) throws -> Bool {
        try read { db in
            let page = try SyncStore.visiblePage(db, owner: owner, collection: SyncCollection.usageSummary,
                kinds: [SyncUsageSummary.Kind.day.rawValue, SyncUsageSummary.Kind.state.rawValue],
                maximumPayloadBytes: SyncCollection.usageDayPayloadLimit, after: nil, limit: 1)
            return !page.payloads.isEmpty
        }
    }

    private func read<T>(_ body: (SyncDatabase) throws -> T) throws -> T {
        do { return try connection.read(body) }
        catch let error as SyncProtocolError where error.code == "usage_snapshot_closed" {
            throw UsageAuthoritySnapshotError.closed
        }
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
        try read { db in
            guard owners.contains(owner) else { return EventPage(events: [], next: nil) }
            return try Self.readEventPage(db, owner: owner, cursor: cursor)
        }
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
                guard let rowID = row[0].int, let key = row[1].bytes else { throw SyncProtocolError("usage_index_row") }
                last = .init(key: key, row: rowID)
                events.append(try Self.decodeEvent(row, owner: owner))
            }
        return .init(events: events, next: Int64(events.count) == pageSize ? last : nil)
    }

    private static func decodeEvent(_ row: [SyncDatabase.Value], owner: String) throws -> UsageSummaryInput.Event {
        guard let id = row[2].text, let position = row[3].int,
              let parser = row[4].int, let tool = row[7].text.flatMap(ToolType.init(rawValue:)),
              let harness = row[8].text, let t = row[9].int, let model = row[10].text,
              let fresh = row[12].int, let output = row[13].int, let read = row[14].int,
              let creation = row[15].int, let long = row[16].int, let keyText = row[21].text else {
            throw SyncProtocolError("usage_index_row")
        }
        return .init(owner: owner, wireID: id, recordKey: keyText, position: position, parser: parser,
            via: row[5].text, nativeID: row[6].text, tool: tool, harness: harness, t: t, model: model,
            status: row[11].text, freshInput: fresh, output: output, cacheRead: read, cacheCreation: creation,
            cache1h: long, reportedCost: row[17].int, basisCost: row[18].int,
            sourceDay: row[19].text, tier: row[20].text)
    }

    // A clean prefix can still have a duplicate in the suffix, even
    // when neither copy changed. Fall back to the global election.
    func independentSuffix(_ cut: Int64) throws -> Bool {
        try read { db in
            try db.all("""
                SELECT 1 FROM usage_remote_events AS recent INDEXED BY usage_remote_ts
                WHERE recent.ts>=? AND recent.native_id IS NOT NULL AND EXISTS (
                    SELECT 1 FROM usage_remote_events AS old
                    WHERE old.native_id=recent.native_id AND old.ts<?)
                LIMIT 1
                """, [.int(cut), .int(cut)]).isEmpty
        }
    }

    nonisolated func selectionStream(from cut: Int64? = nil) -> SelectionStream {
        SelectionStream(legacyReader: self) { [connection, owners] consume in
            try connection.read { db in
                var batch: [UsageSummaryInput.Event] = []
                var visited = 0
                let source = cut == nil ? "usage_remote_events" : "usage_remote_events INDEXED BY usage_remote_ts"
                let predicate = cut == nil ? "" : "ts>=? AND "
                for condition in ["IS NOT NULL ORDER BY native_id", "IS NULL"] {
                    try db.rows("""
                        SELECT device,record_key,wire_id,position,parser,via,native_id,tool,harness,ts,model,status,
                               fresh_input,output,cache_read,cache_creation,cache_1h,reported_cost,basis_cost,source_day,service_tier,
                               hex(record_key)
                        FROM \(source) WHERE \(predicate)via IS NULL AND native_id \(condition)
                        """, cut.map { [.int($0)] } ?? []) { row in
                        try Task.checkCancellation()
                        visited += 1
                        if visited % 128 == 0 { try connection.checkOpen() }
                        guard let owner = row[0].text, owners.contains(owner) else { return }
                        let event = try Self.decodeEvent(row, owner: owner)
                        if batch.count >= 4096, event.nativeID == nil || batch.last?.nativeID != event.nativeID {
                            try connection.checkOpen()
                            try consume(batch)
                            try connection.checkOpen()
                            batch.removeAll(keepingCapacity: true)
                        }
                        batch.append(event)
                    }
                }
                try connection.checkOpen()
                if !batch.isEmpty { try consume(batch) }
            }
        }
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
        try read { db in
            guard owners.contains(owner) else { return LegacyPage(facts: [], next: nil) }
            return try Self.readLegacyPage(db, owner: owner, subject: subject, via: via, cursor: cursor)
        }
    }

    private static func readLegacyPage(_ db: SyncDatabase, owner: String, subject: String, via: String,
                                       cursor: LegacyCursor?, retainPayload: Bool = true) throws -> LegacyPage {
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
                guard let fact = try SyncStore.decodeIndexedLegacyFact(row, retainPayload: retainPayload),
                      let lid = row[3].text, let key = row[4].bytes else {
                    throw SyncProtocolError("usage_legacy_index_row")
                }
                facts.append(fact)
                last = .init(lid: lid, key: key)
            }
        return .init(facts: facts, next: Int64(facts.count) == pageSize ? last : nil)
    }

    package func trustedCoverage(owner: String, before head: Int64) throws -> [UsageSummaryInput.TrustedLegacySet] {
        try read {
            guard owners.contains(owner) || retiredBefore[owner] == head else { return [] }
            return try SyncStore.trustedLegacyCoverage($0, owner: owner, before: head)
        }
    }

    private let trustedReaderID = UUID()

    package struct TrustedCursor: Sendable {
        fileprivate let reader: UUID
        fileprivate let owner: String
        fileprivate let subject: String
        fileprivate let head: Int64
        fileprivate var count: Int64 = 0
        fileprivate var lastLID: String?
        fileprivate var digest = SHA256()
    }

    package struct TrustedPage: Sendable {
        package let facts: [UsageSummaryInput.LegacyFact]
        package let next: TrustedCursor?
    }

    /// A caller may consume a page provisionally, but only the successful
    /// terminal page authenticates the entire set against its coverage.
    package func trustedPage(owner: String, subject: String, head: Int64, after: TrustedCursor? = nil,
                             retainPayload: Bool = true) throws -> TrustedPage {
        try read { db in
            let error = UsageAuthoritySnapshotError.invalidTrustedHistory(owner: owner, subject: subject)
            let bindings: [SyncDatabase.Value] = [.text(owner), .text(subject), .int(head)]
            guard owners.contains(owner) || head < (retiredBefore[owner] ?? 0),
                  let data = try db.all("""
                    SELECT coverage FROM usage_legacy_trusted WHERE importer=? AND subject=? AND head=?
                    """, bindings).first?.first?.bytes,
                  let payload = try? SyncJSON.parse(data), let coverage = UsageSummaryInput.coverage(payload),
                  coverage.subject == subject, !coverage.hasRejectedPart else { throw error }
            var cursor = after ?? TrustedCursor(reader: trustedReaderID, owner: owner, subject: subject, head: head)
            guard cursor.reader == trustedReaderID, cursor.owner == owner, cursor.subject == subject,
                  cursor.head == head else { throw error }

            var facts: [UsageSummaryInput.LegacyFact] = []
            try db.rows("""
                SELECT f.tool,f.hour,f.fact,f.ordinal FROM usage_legacy_trusted_facts f
                JOIN usage_legacy_trusted t ON t.importer=f.importer AND t.subject=f.subject
                WHERE f.importer=? AND f.subject=? AND t.head=? AND f.ordinal>=? ORDER BY f.ordinal LIMIT ?
                """, bindings + [.int(cursor.count), .int(Self.pageSize)]) { row in
                try Task.checkCancellation()
                guard row[3].int == cursor.count,
                      let fact = try? SyncStore.decodeIndexedLegacyFact(row, retainPayload: retainPayload),
                      cursor.lastLID.map({ $0.utf8.lexicographicallyPrecedes(fact.lid.utf8) }) ?? true else { throw error }
                cursor.count += 1
                guard cursor.count <= coverage.factCount else { throw error }
                cursor.lastLID = fact.lid
                cursor.digest.update(data: SyncCrypto.fields(.text(fact.lid), .text(fact.hash)))
                facts.append(fact)
            }
            if Int64(facts.count) == Self.pageSize {
                return TrustedPage(facts: facts, next: cursor)
            }
            guard cursor.count == coverage.factCount,
                  SyncCrypto.b64(Data(cursor.digest.finalize())) == coverage.factsDigest else { throw error }
            return TrustedPage(facts: facts, next: nil)
        }
    }

    func materialize(_ metadata: UsageSummaryInput, heads: [SyncUsageSummary.InputHead], streaming: Bool = false)
        throws -> UsageSummaryInput {
        try read { _ in () }
        var input = metadata
        for head in heads {
            var events: [UsageSummaryInput.Event] = []
            var cursor: EventCursor?
            if streaming {
                // Handoff planning needs only the earliest eligible writer timestamp.
                if input.full[head.owner] == nil, !input.reference.states.isEmpty || !input.handoffs.isEmpty || !input.subjects.isEmpty || input.devices.contains(where: { $0.marker != nil }) {
                    try read { db in
                        try db.rows("""
                            SELECT tool, MIN(ts) FROM usage_remote_events
                            WHERE device=? AND via IS NULL GROUP BY tool
                            """, [.text(head.owner)]) { row in
                            guard let tool = row[0].text.flatMap(ToolType.init(rawValue:)), tool.supportsTokenCost,
                                  let t = row[1].int else { return }
                            events.append(.init(owner: head.owner, wireID: "", recordKey: "", position: 0, parser: 0,
                                nativeID: nil, tool: tool, harness: "", t: t, model: "", freshInput: 0))
                        }
                    }
                }
            } else {
                repeat {
                    try Task.checkCancellation()
                    let page = try eventPage(owner: head.owner, after: cursor)
                    events.append(contentsOf: page.events)
                    cursor = page.next
                } while cursor != nil
            }
            if input.full[head.owner] != nil {
                input.full[head.owner]?.events = events
            } else {
                input.writerEvents[head.owner] = events
            }
        }
        var limits = retiredBefore
        for head in heads where input.full[head.owner] != nil { limits[head.owner] = head.number }
        for (owner, limit) in limits.sorted(by: { $0.key < $1.key }) {
            for var trusted in try trustedCoverage(owner: owner, before: limit) {
                do {
                    var cursor: TrustedCursor?
                    repeat {
                        let page = try trustedPage(owner: owner, subject: trusted.subject, head: trusted.head,
                                                   after: cursor, retainPayload: false)
                        if !streaming { trusted.facts.append(contentsOf: page.facts) }
                        cursor = page.next
                    } while cursor != nil
                    // A successful terminal page verified the entire set.
                    input.trusted.append(trusted)
                } catch UsageAuthoritySnapshotError.invalidTrustedHistory {
                    if !input.legacyFeeds.contains(where: { $0.importer == trusted.importer && $0.subject == trusted.subject }) {
                        var rejected = trusted.coverage
                        rejected.hasRejectedPart = true
                        input.legacyFeeds.append(UsageSummaryInput.LegacyFeed(importer: trusted.importer,
                            subject: trusted.subject, via: rejected.via, head: trusted.head,
                            headHash: trusted.headHash, coverage: rejected, facts: []))
                    }
                }
            }
        }
        if streaming { return input }
        for index in input.legacyFeeds.indices {
            let feed = input.legacyFeeds[index]
            var cursor: LegacyCursor?
            repeat {
                try Task.checkCancellation()
                let page = try read {
                    try Self.readLegacyPage($0, owner: feed.importer, subject: feed.subject, via: feed.via,
                                            cursor: cursor, retainPayload: false)
                }
                input.legacyFeeds[index].facts.append(contentsOf: page.facts)
                cursor = page.next
            } while cursor != nil
        }
        return input
    }

    /// All writes in the visitor are provisional until the final count
    /// and digest match. Only a completed projection can enter the cache.
    nonisolated func streamLegacy(_ set: UsageSummaryInput.TrustedLegacySet, current: Bool,
                                  visit: (UsageSummaryInput.LegacyFact) throws -> Void) throws {
        let coverage = set.coverage
        let error = SyncProtocolError("usage_legacy_digest")
        guard !coverage.hasRejectedPart else { throw error }
        var hash = SHA256()
        var last: String?
        var count: Int64 = 0
        let sql = current ? """
            SELECT tool,hour,fact,lid FROM usage_legacy_facts
            WHERE owner=? AND subject=? AND via=? ORDER BY lid,record_key
            """ : """
            SELECT tool,hour,fact,ordinal FROM usage_legacy_trusted_facts
            WHERE importer=? AND subject=? ORDER BY ordinal
            """
        let args: [SyncDatabase.Value] = [.text(set.importer), .text(set.subject), current ? .text(coverage.via) : .int(set.head)]
        try connection.read { db in
            try db.rows(sql, current ? args : Array(args.prefix(2))) { row in
                if count % 128 == 0 { try connection.checkOpen() }
                guard count < coverage.factCount,
                      let fact = try? SyncStore.decodeIndexedLegacyFact(row, retainPayload: false),
                      current ? row[3].text == fact.lid : row[3].int == count,
                      last.map({ $0.utf8.lexicographicallyPrecedes(fact.lid.utf8) }) ?? true else { throw error }
                hash.update(data: SyncCrypto.fields(.text(fact.lid), .text(fact.hash)))
                try visit(fact)
                count += 1
                last = fact.lid
            }
        }
        guard count == coverage.factCount, SyncCrypto.b64(Data(hash.finalize())) == coverage.factsDigest else { throw error }
    }

    private let owners: Set<String>
}

extension DeviceSyncEngine {
    package func closeUsageAuthorityReads() async {
        usageAuthorityReadsPaused = true
        await store.closeUsageReadConnections()
    }

    package func usageAuthoritySnapshot(now: Int64, pricing: UsageSummaryInput.Pricing,
                                        scope: UsageSummaryInput.Scope = .group,
                                        reference: UsageSummaryInput.Reference? = nil,
                                        term: UsageSummaryInput.Term? = nil,
                                        allowMissingAcceptedState: Bool = false) async throws -> UsageAuthoritySnapshot {
        try await captureUsageAuthority(now: now, pricing: pricing, scope: scope, reference: reference, term: term,
                                        allowMissingAcceptedState: allowMissingAcceptedState, beforePin: {})
    }

    #if DEBUG
    package func usageAuthoritySnapshot(now: Int64, pricing: UsageSummaryInput.Pricing,
                                        afterControls: @Sendable () async throws -> Void) async throws -> UsageAuthoritySnapshot {
        try await captureUsageAuthority(now: now, pricing: pricing, scope: .group, reference: nil, term: nil,
                                        allowMissingAcceptedState: false, beforePin: afterControls)
    }
    #endif

    private func captureUsageAuthority(now: Int64, pricing: UsageSummaryInput.Pricing, scope: UsageSummaryInput.Scope,
                                       reference: UsageSummaryInput.Reference?, term: UsageSummaryInput.Term?,
                                       allowMissingAcceptedState: Bool, beforePin: () async throws -> Void) async throws -> UsageAuthoritySnapshot {
        for delay in [25, 50, 0] {
            guard !isDisabled(), !usageAuthorityReadsPaused, let current = context, current.configuration.phase == .member,
                  let pin = current.pin, let roster = pin.latest, !pin.forked,
                  roster.devices[current.device]?.kind == .full, roster.devices[current.device]?.active == true else {
                throw UsageAuthoritySnapshotError.notMember
            }
            let mark = try await store.usageSummaryReadMark(includeDevice: true)
            try await beforePin()
            guard !isDisabled(), !usageAuthorityReadsPaused, context?.workspace == current.workspace, context?.device == current.device else {
                throw UsageAuthoritySnapshotError.notMember
            }
            do {
                try Self.checkRevokedOwners(roster: roster, mark: mark)
                let captured = try await store.captureAuthorityIndex(roster: roster, mark: mark,
                    workspace: current.workspace, device: current.device, now: now, pricing: pricing, scope: scope,
                    reference: reference, term: term,
                    allowMissingAcceptedState: allowMissingAcceptedState, readDisabled: usageReadDisabled)
                do {
                    let reader = SyncViewer(engine: self)
                    guard let controls = try await reader.usageSummaryControls(pin: pin, mark: mark,
                        previous: captured.previous, connection: captured.connection) else {
                        throw UsageAuthoritySnapshotError.changing
                    }
                    guard !isDisabled(), !usageAuthorityReadsPaused, context?.workspace == current.workspace, context?.device == current.device else {
                        throw UsageAuthoritySnapshotError.notMember
                    }
                    try captured.connection.read { _ in () }
                    let heads = captured.heads.filter { !controls.omittable.contains($0.owner) }
                    var retiredBefore: [String: Int64] = [:]
                    for entry in captured.metadata.devices where entry.kind == .full && entry.revoked && entry.unavailable {
                        retiredBefore[entry.id] = roster.devices[entry.id]?.last?[SyncCollection.usage]?.number
                    }
                    let facts = UsageAuthorityFactReader(connection: captured.connection, owners: Set(heads.map(\.owner)),
                                                         retiredBefore: retiredBefore)
                    return UsageAuthoritySnapshot(roster: pin, inputs: heads, metadata: captured.metadata,
                                                  controls: controls, facts: facts, mark: mark,
                                                  lastAccepted: captured.previous, previouslyAdopted: captured.adopted,
                                                  localEvidence: captured.evidence, delta: captured.delta)
                } catch {
                    captured.connection.close()
                    if let error = error as? SyncProtocolError, error.code == "usage_snapshot_closed" {
                        throw UsageAuthoritySnapshotError.closed
                    }
                    throw error
                }
            } catch UsageAuthoritySnapshotError.changing {
                if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            }
        }
        throw UsageAuthoritySnapshotError.changing
    }

    private static func checkRevokedOwners(roster: SyncRoster, mark: SyncStore.UsageSummaryReadMark) throws {
        for owner in roster.devices.values.sorted(by: { $0.id < $1.id }) where !owner.active {
            for (collection, verified, visible) in [(SyncCollection.usage, mark.usage, mark.visibleUsage),
                (SyncCollection.usageSummary, mark.summary, mark.visibleSummary)] {
                guard let last = owner.last?[collection] else { continue }
                let head = try verified[owner.id].map { try SyncHead(SyncJSON.parse($0)) }
                if SyncUsageSummary.unavailable(owner, collection: collection, verified: head) { continue }
                guard head?.checkpoint == last, verified[owner.id] == visible[owner.id] else {
                    throw UsageAuthoritySnapshotError.revokedOwnerNotDrained(owner: owner.id, collection: collection)
                }
            }
        }
    }
}

extension SyncStore {
    fileprivate func captureAuthorityIndex(roster: SyncRoster, mark: UsageSummaryReadMark, workspace: String,
        device: String, now: Int64, pricing: UsageSummaryInput.Pricing, scope: UsageSummaryInput.Scope,
        reference: UsageSummaryInput.Reference?, term: UsageSummaryInput.Term?,
        allowMissingAcceptedState: Bool, readDisabled: @escaping @Sendable () -> Bool) throws
        -> (connection: SyncUsageReadConnection, metadata: UsageAuthorityMetadata,
            heads: [SyncUsageSummary.InputHead], previous: SyncUsageSummary.PublishedResult?, adopted: Bool, evidence: UsageAuthorityLocalEvidence, delta: SyncJSON?) {
        let configuration = try metadata("configuration")
        guard configuration?["workspace"]?.text == workspace, configuration?["device"]?.text == device else {
            throw UsageAuthoritySnapshotError.notMember
        }
        guard try usageSummaryReadMark(includeDevice: true) == mark, try roster.wire.encoded() == mark.roster else {
            throw UsageAuthoritySnapshotError.changing
        }
        let previous = try lastAcceptedUsageSummary()
        let adopted = try metadata("usage_summary_adopted")?.text == workspace
        if adopted, previous == nil, !allowMissingAcceptedState {
            throw UsageAuthoritySnapshotError.missingAcceptedState
        }
        var applied = reference ?? UsageSummaryInput.Reference()
        if let previous {
            let states: [UsageSummaryState]
            do { states = try previous.states.map { try SyncUsageSummary.state($0) } }
            catch { throw UsageAuthoritySnapshotError.missingAcceptedState }
            guard states.count == previous.manifest.stateCount else { throw UsageAuthoritySnapshotError.missingAcceptedState }
            let subjects = Set(states.map(\.subject))
            applied.states = applied.states.filter { !subjects.contains($0.subject) } + states
        }
        let db = try db()
        var devices: [UsageSummaryInput.Device] = []
        var full: [String: UsageSummaryInput.Full] = [:]
        var legacyFeeds: [UsageSummaryInput.LegacyFeed] = []
        var heads: [SyncUsageSummary.InputHead] = []
        for owner in roster.devices.keys.sorted() {
            try Task.checkCancellation()
            guard let entry = roster.devices[owner], entry.kind == .full || entry.isWriter else { continue }
            let device = try authorityDeviceEvidence(entry, mark: mark)
            let verifiedUsage = try mark.usage[owner].map { try SyncHead(SyncJSON.parse($0)) }
            let unavailable = SyncUsageSummary.unavailable(entry, collection: SyncCollection.usage, verified: verifiedUsage)
            devices.append(.init(id: owner, kind: entry.kind == .full ? .full : .writer, revoked: !entry.active,
                unavailable: unavailable, deviceHeadVerified: device.verified,
                marker: device.marker, timeZone: device.timeZone, name: device.name))
            guard !unavailable, entry.active || entry.last?[SyncCollection.usage] != nil,
                  let bytes = mark.visibleUsage[owner] else { continue }
            let head = try SyncHead(SyncJSON.parse(bytes))
            let binding: [SyncDatabase.Value] = [.text(owner)]
            let indexed = try db.all("SELECT head FROM usage_index_heads WHERE owner=?", binding).first?.first?.int
            let legacy = try db.all("""
                SELECT head FROM usage_legacy_index_heads WHERE owner=? AND collection='usage'
                """, binding).first?.first?.int
            guard indexed == head.number else {
                throw UsageAuthoritySnapshotError.indexBehind(owner: owner, collection: SyncCollection.usage)
            }
            guard entry.kind != .full || legacy == head.number else {
                throw UsageAuthoritySnapshotError.indexBehind(owner: owner, collection: "legacy-usage")
            }
            heads.append(.init(owner: owner, checkpoint: head.checkpoint))

            if entry.kind == .full {
                full[owner] = try Self.authorityDayRows(db, owner: owner)
                legacyFeeds += try Self.authorityLegacyCoverage(db, owner: owner, head: head)
            }
        }
        let retention = try self.metadata("usage_index_retention_start")?.number
        if retention == nil, let head = heads.first {
            throw UsageAuthoritySnapshotError.indexBehind(owner: head.owner, collection: "usage-retention")
        }
        let catalogue = UsageAuthorityMetadata(devices: devices, full: full, legacyFeeds: legacyFeeds,
            retentionStart: retention, reference: applied, term: term, now: now, scope: scope, pricing: pricing,
            closedGrants: try closedUsageGrants(workspace: workspace))
        let evidence = try usageAuthorityLocalEvidence(roster: roster, mark: mark)
        let delta = try metadata("usage_selection_delta")
        return (try openUsageReadConnection(disabled: readDisabled), catalogue, heads, previous, adopted, evidence, delta)
    }

    func usageAuthorityLocalEvidence(roster: SyncRoster, mark: UsageSummaryReadMark) throws -> UsageAuthorityLocalEvidence {
        var devices: [String: UsageAuthorityLocalEvidence.Device] = [:]
        for entry in roster.devices.values where entry.kind == .full || entry.isWriter {
            devices[entry.id] = try authorityDeviceEvidence(entry, mark: mark)
        }
        return try .init(usageGeneration: metadata("usage_authority_index_generation")?.text,
            legacyGeneration: metadata("usage_authority_legacy_generation")?.text,
            retentionStart: metadata("usage_index_retention_start")?.number, devices: devices)
    }

    private func authorityDeviceEvidence(_ entry: SyncRoster.Device, mark: UsageSummaryReadMark) throws
        -> UsageAuthorityLocalEvidence.Device {
        let head = try mark.visibleDevice[entry.id].map { try SyncHead(SyncJSON.parse($0)) }
        let verified = head != nil && (entry.active || head?.checkpoint == entry.last?["device"])
        let device = verified ? try visible(owner: entry.id, collection: "device").first : nil
        var marker: UsageSummaryInput.Marker?
        if let via = device?["replaces"]?["via"]?.text, let hour = device?["replaces"]?["hour"]?.text,
           let timestamp = UsageSummaryInput.hourValue(hour) {
            marker = .init(via: via, hour: timestamp)
        }
        return .init(verified: device != nil, name: device?["name"]?.text, timeZone: device?["time_zone"]?.text, marker: marker)
    }

    static func authorityDayRows(_ db: SyncDatabase, owner: String) throws -> UsageSummaryInput.Full {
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
