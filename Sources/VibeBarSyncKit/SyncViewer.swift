import Foundation

public enum SyncViewTranscriptState: Sendable, Equatable {
    case available(SyncViewTranscript)
    /// Asked of the device that holds the session; the body arrives with a later feed page.
    case requested
    case sharingDisabled
    case notFound
}

/// The read side a viewer device shows: what the other devices published,
/// selected the way the documented collections say. It holds no provider
/// credential and fetches nothing from a provider.
public actor SyncViewer {
    public nonisolated let engine: DeviceSyncEngine
    private let wallSeconds: @Sendable () -> Int64
    private var requests: [String: (nonce: String, target: String, expires: Int64)] = [:]
    private var clearedRequests = false
    package var usageSummaryMismatch: (workspace: String, head: Data, since: Duration)?
    private var forecastLanes: (revision: UInt64, devices: [String], lanes: SyncViewQuotaForecastLanes)?

    public init(engine: DeviceSyncEngine,
                wallSeconds: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) }) {
        self.engine = engine
        self.wallSeconds = wallSeconds
    }

    /// Page size for the day totals: small records, so a page stays well
    /// under a megabyte.
    static let usageDayPageSize = 256
    /// Page size for session blocks, each at most `sessionBlockLimit`.
    static let sessionPageSize = 32

    /// Feeds `consume` every visible record of `kinds` that `owners` hold, a
    /// page at a time and owners in ascending id order, so the reader keeps
    /// only what it folds the records into. False, with nothing more read,
    /// once `fetch` answers nil (the host turned the engine off).
    package static func readPages(
        owners: [String], kinds: [String], pageSize: Int,
        fetch: (_ owner: String, _ after: SyncStore.VisibleCursor?, _ limit: Int) async throws -> SyncStore.VisiblePage?,
        consume: (_ owner: String, _ payload: SyncJSON) -> Void
    ) async throws -> Bool {
        try await readPages(owners: owners, kinds: kinds, pageSize: pageSize, fetch: fetch) {
            owner, payload, _ in consume(owner, payload)
        }
    }

    static func readPages(
        owners: [String], kinds: [String], pageSize: Int,
        fetch: (_ owner: String, _ after: SyncStore.VisibleCursor?, _ limit: Int) async throws -> SyncStore.VisiblePage?,
        consume: (_ owner: String, _ payload: SyncJSON, _ head: Int64) -> Void
    ) async throws -> Bool {
        for owner in owners.sorted() {
            var cursor: SyncStore.VisibleCursor?
            repeat {
                try Task.checkCancellation()
                guard let page = try await fetch(owner, cursor, pageSize) else { return false }
                for (payload, head) in zip(page.payloads, page.headNumbers) { consume(owner, payload, head) }
                cursor = page.next
            } while cursor != nil
        }
        return true
    }

    /// How many times a paged read rescans after the collection changed
    /// underneath it, before it settles for the last scan.
    static let rescans = 2

    /// Runs `scan` until a whole scan ran with the collection unchanged —
    /// `mark` equal before and after it — at most `rescans` more times, and
    /// returns the last scan. Pages are separate queries, and a feed page
    /// applied between two of them would otherwise leave a reader holding
    /// half of an owner's old records and half of its new ones. Nil, with
    /// nothing more read, once `mark` or `scan` answers nil (the host turned
    /// the engine off).
    ///
    /// When the mark still moves after the last rescan, the last scan is
    /// returned anyway, possibly mixing two versions of an owner's records.
    /// It holds only verified records — every page reads the visible phase —
    /// and the next reload replaces it.
    package static func consistent<Mark: Equatable, Result>(
        rescans: Int = SyncViewer.rescans, requireStable: Bool = false, mark: () async throws -> Mark?, scan: () async throws -> Result?
    ) async throws -> Result? {
        var last: Result?
        for _ in 0...max(0, rescans) {
            guard let before = try await mark(), let result = try await scan() else { return nil }
            last = result
            guard let after = try await mark() else { return nil }
            if after == before { return result }
        }
        return requireStable ? nil : last
    }

    /// `consistent`, marked by the collection's verified revision and every
    /// owner's visible head (`DeviceSyncEngine.visibleMark`).
    private func consistent<Result>(_ collection: String,
                                    scan: () async throws -> Result?) async throws -> Result? {
        let engine = engine
        return try await Self.consistent(mark: { try await engine.visibleMark(collection) }, scan: scan)
    }

    /// Reads only the records of `kinds`, each at most `maximumPayloadBytes`,
    /// from the store; see `SyncStore.visiblePage`.
    private func readPages(_ collection: String, kinds: [String], maximumPayloadBytes: Int, pageSize: Int,
                           includingRevoked: Bool, consume: (String, SyncJSON) -> Void) async throws -> Bool {
        let owners = await engine.devices()
            .filter { !$0.isLocal && (includingRevoked || $0.state != .revoked) }.map(\.id)
        let engine = engine
        return try await Self.readPages(owners: owners, kinds: kinds, pageSize: pageSize, fetch: { owner, after, limit in
            try await engine.visibleRecordPage(owner: owner, collection: collection, kinds: kinds,
                                               maximumPayloadBytes: maximumPayloadBytes, after: after, limit: limit)
        }, consume: consume)
    }

    /// Read with the Mac's bounds: two rows are enough to know a device
    /// holding more than its one quota record is ignored.
    public func quota() async throws -> [SyncViewQuotaAccount] {
        try await quotaSnapshot().accounts
    }

    /// The accounts `quota()` returns plus the arrangement a Mac published
    /// for them; feed both to `SyncQuotaLayout.make`.
    public func quotaSnapshot() async throws -> SyncViewQuota {
        var records: [String: [SyncJSON]] = [:]
        for device in await engine.devices() where !device.isLocal && device.state != .revoked {
            try Task.checkCancellation()
            guard let rows = try await engine.visibleRecords(owner: device.id, collection: SyncCollection.quota, limit: 2,
                                                             maximumPayloadBytes: SyncCollection.quotaPayloadLimit)
            else { return .empty }
            records[device.id] = rows
        }
        return SyncViewerPayloads.quotaSnapshot(records, now: wallSeconds())
    }

    /// Every other device's `quota-forecast` lanes, read with the Mac's
    /// count and size caps. Cached until the collection's verified revision
    /// or the set of devices changes. Empty, and the cache left alone, while
    /// the host has turned the engine off.
    public func quotaForecastLanes() async throws -> SyncViewQuotaForecastLanes {
        guard !(await engine.isDisabled()) else { return .empty }
        let revision = await engine.collectionRevision(SyncQuotaForecast.collection)
        let devices = await engine.devices().filter { !$0.isLocal && $0.state != .revoked }.map(\.id).sorted()
        // The switch can flip while the lines above wait on the engine: look
        // again before trusting the cache and again before filling it.
        guard !(await engine.isDisabled()) else { return .empty }
        if let cached = forecastLanes, cached.revision == revision, cached.devices == devices { return cached.lanes }
        var records: [String: [SyncJSON]] = [:]
        for device in devices {
            try Task.checkCancellation()
            // One row over the cap is enough to know the device is ignored.
            guard let rows = try await engine.visibleRecords(owner: device, collection: SyncQuotaForecast.collection,
                                                             limit: SyncQuotaForecast.maximumLanes + 1,
                                                             maximumPayloadBytes: SyncQuotaForecast.maximumBytes)
            else { return .empty }
            records[device] = rows
        }
        let lanes = SyncViewerPayloads.quotaForecastLanes(records, now: wallSeconds())
        guard !(await engine.isDisabled()) else { return .empty }
        forecastLanes = (revision, devices, lanes)
        return lanes
    }

    /// The forecast a Mac draws on this bucket's quota bar: the verdict,
    /// the projected range at reset and the evidence behind it. See
    /// `SyncViewerPayloads.quotaForecast` for the rule and for `activity`.
    public func quotaForecast(account: SyncViewQuotaAccount, bucket: SyncViewQuotaBucket,
                              activity: QuotaActivityContext = .empty,
                              allowsPostResetGrace: Bool = false) async throws -> SyncViewQuotaForecast {
        let lanes = try await quotaForecastLanes()
        return SyncViewerPayloads.quotaForecast(account: account, bucket: bucket, lanes: lanes, activity: activity,
                                                now: Date(timeIntervalSince1970: Double(wallSeconds())),
                                                allowsPostResetGrace: allowsPostResetGrace)
    }

    /// Every session other active devices list, newest first. Reads only
    /// `session_block` records within `SyncCollection.sessionBlockLimit`, a
    /// page at a time, and rescans when the collection changed during the
    /// read (see `consistent`), so the list is one version of each device's
    /// blocks.
    public func sessions() async throws -> [SyncViewSession] {
        let now = wallSeconds()
        return try await consistent(SyncCollection.session) { () async throws -> [SyncViewSession]? in
            var rows = SyncViewerPayloads.SessionAccumulator(now: now)
            guard try await readPages(SyncCollection.session, kinds: SyncViewerPayloads.sessionKinds,
                                      maximumPayloadBytes: SyncCollection.sessionBlockLimit,
                                      pageSize: Self.sessionPageSize, includingRevoked: false,
                                      consume: { rows.add($1, device: $0) }) else { return nil }
            return rows.sessions()
        } ?? []
    }

    /// Daily totals from every other device, a removed device's included:
    /// the usage it published before it left is still history.
    ///
    /// Only the day records are read (`usage_cost_day` and `usage_token_day`,
    /// each at most `SyncCollection.usageDayPayloadLimit`), a page at a time.
    /// The collection's request detail — `usage_hour` records, hundreds of
    /// megabytes on a Mac with a long history — is skipped in SQLite and
    /// never opened, so the cost of a reload follows the number of days, not
    /// the size of the history. A scan the collection changed under is
    /// repeated (see `consistent`), so totals never mix two versions of a
    /// device's days.
    public func usageDays() async throws -> [SyncViewUsageDay] {
        try await consistent(SyncCollection.usage) { () async throws -> [SyncViewUsageDay]? in
            var totals = SyncViewerPayloads.UsageDayAccumulator()
            guard try await readPages(SyncCollection.usage, kinds: SyncViewerPayloads.usageDayKinds,
                                      maximumPayloadBytes: SyncCollection.usageDayPayloadLimit,
                                      pageSize: Self.usageDayPageSize, includingRevoked: true,
                                      consume: { totals.add($1, device: $0) }) else { return nil }
            return totals.days()
        } ?? []
    }

    /// Presence other devices list. `sources` stays empty: a viewer reads no agent logs.
    public func announce(name: String, appVersion: String, platform: String = "ios") async throws {
        try await engine.sendHeartbeat(.object([
            "name": .string(name), "platform": .string(platform), "app_version": .string(appVersion),
            "time_zone": .string(TimeZone.current.identifier), "sleep": .bool(false), "sources": .object([:])
        ]))
    }

    /// The newest shared copy of `session`, read a few records per page and
    /// rescanned when the collection changed during the read (see
    /// `consistent`). Nil when none is stored, or when the host turned the
    /// engine off part way (`disabled` true then).
    private func stored(_ session: SyncViewSession) async throws -> (body: SyncViewTranscript?, disabled: Bool) {
        let needle = try SyncJSON.string(session.sessionID).encoded()
        let now = wallSeconds()
        let engine = engine
        let found = try await consistent(SyncCollection.transcript) { () async throws -> SyncViewTranscript?? in
            var newest: SyncViewTranscript?
            let owners = await engine.devices().filter { !$0.isLocal && $0.state != .revoked }.map(\.id)
            // Transcripts are the largest records a viewer opens: a few per
            // page, each within the transcript bound, and only the newest kept.
            let finished = try await Self.readPages(owners: owners, kinds: ["transcript"], pageSize: 4,
                                                    fetch: { owner, after, limit in
                try await engine.visibleRecordPage(owner: owner, collection: SyncCollection.transcript,
                                                   kinds: ["transcript"],
                                                   maximumPayloadBytes: SyncCollection.transcriptPayloadLimit,
                                                   after: after, limit: limit, containing: needle)
            }, consume: { owner, payload in
                guard let body = SyncViewerPayloads.transcript(payload, device: owner, now: now),
                      body.provider == session.provider, body.sessionID == session.sessionID,
                      // A copy older than the listed activity misses the newest turns: ask again.
                      body.activeAt >= session.activeAt,
                      newest.map({ $0.activeAt < body.activeAt }) ?? true else { return }
                newest = body
            })
            return finished ? .some(newest) : nil
        }
        guard let found else { return (nil, true) }
        return (found, false)
    }

    /// Page size for the request answers one target device holds.
    static let requestPageSize = 16

    /// The answer `target` published to the request `nonce`, rescanned when
    /// the collection changed during the read (see `consistent`).
    /// `.some(nil)` when no answer is there yet; nil when the host turned
    /// the engine off (`transcript(for:)` then throws `SyncStoreError.disabled`).
    private func answer(target: String, nonce: String, recipient: String,
                        now: Int64) async throws -> SyncTranscriptRequestStatus?? {
        let engine = engine
        return try await consistent(SyncCollection.request) { () async throws -> SyncTranscriptRequestStatus?? in
            try await Self.findAnswer(nonce: nonce, recipient: recipient, now: now, fetch: { after, limit in
                try await engine.visibleRecordPage(owner: target, collection: SyncCollection.request,
                                                   kinds: ["transcript_response"],
                                                   maximumPayloadBytes: SyncCollection.requestPayloadLimit,
                                                   after: after, limit: limit, containing: Data(nonce.utf8))
            })
        }
    }

    /// Reads one device's `transcript_response` records a bounded page at a
    /// time (`requestPageSize`) until the exact answer to `nonce` for
    /// `recipient` is found, however many other records merely contain the
    /// nonce's bytes. `.some(nil)` when the pages ran out without it; nil,
    /// with nothing more read, once `fetch` answers nil.
    package static func findAnswer(
        nonce: String, recipient: String, now: Int64, pageSize: Int = requestPageSize,
        fetch: (_ after: SyncStore.VisibleCursor?, _ limit: Int) async throws -> SyncStore.VisiblePage?
    ) async throws -> SyncTranscriptRequestStatus?? {
        var cursor: SyncStore.VisibleCursor?
        repeat {
            try Task.checkCancellation()
            guard let page = try await fetch(cursor, pageSize) else { return nil }
            if let status = SyncViewerPayloads.transcriptResponse(page.payloads, nonce: nonce, recipient: recipient,
                                                                  now: now) {
                return .some(status)
            }
            cursor = page.next
        } while cursor != nil
        return .some(nil)
    }

    /// The shared copy when one has arrived; otherwise ask the device that
    /// listed the session and report what it answered so far. Calling again
    /// reuses the outstanding request until it expires.
    public func transcript(for session: SyncViewSession) async throws -> SyncViewTranscriptState {
        let stored = try await stored(session)
        if let body = stored.body {
            requests[session.id] = nil
            return .available(body)
        }
        // The host turned the engine off part way: ask nothing, as a
        // submit would refuse.
        guard !stored.disabled else { throw SyncStoreError.disabled }
        guard let local = await engine.membership()?.device else { throw SyncProtocolError("not_configured") }
        let now = wallSeconds()
        if let pending = requests[session.id], pending.expires > now {
            // Turned off while the answer was read: the same error the
            // stored-copy read gives, not a request still waiting.
            guard let answer = try await answer(target: pending.target, nonce: pending.nonce, recipient: local, now: now)
            else { throw SyncStoreError.disabled }
            switch answer {
            case .sharingDisabled: return .sharingDisabled
            case .notFound: return .notFound
            case .available, nil: return .requested
            }
        }
        let nonce = UUID().uuidString.lowercased()
        let request = SyncViewerPayloads.transcriptRequest(nonce: nonce, target: session.device, provider: session.provider,
                                                           sessionID: session.sessionID, now: now)
        // Requests an earlier launch left behind have expired or been
        // answered; a reset drops them and their tombstones in one commit.
        let expired = requests.filter { $0.value.expires <= now }
        for key in expired.keys { requests[key] = nil }
        let removals = expired.values.map { SyncMutation(identifier: "request/\($0.nonce)", payload: nil) }
        // Claim the one reset and the pending entry before suspending: a
        // second call arriving meanwhile must neither reset again nor ask twice.
        let reset = !clearedRequests
        clearedRequests = true
        requests[session.id] = (nonce, session.device, now + SyncViewerPayloads.requestLifetime)
        do {
            try await engine.submit(collection: SyncCollection.request, changes: removals + [request], reset: reset)
        } catch {
            // The reset stays claimed: another call may have published since,
            // and what an earlier launch left behind expires on its own.
            if requests[session.id]?.nonce == nonce { requests[session.id] = nil }
            throw error
        }
        return .requested
    }
}
