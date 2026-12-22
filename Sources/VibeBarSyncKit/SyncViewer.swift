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
    private var forecastLanes: (revision: UInt64, devices: [String], lanes: SyncViewQuotaForecastLanes)?

    public init(engine: DeviceSyncEngine,
                wallSeconds: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970) }) {
        self.engine = engine
        self.wallSeconds = wallSeconds
    }

    /// A removed device no longer reports quota or sessions, but the usage
    /// it published before it left is still history.
    private func records(_ collection: String, includingRevoked: Bool = false) async throws -> [String: [SyncJSON]] {
        var result: [String: [SyncJSON]] = [:]
        for device in await engine.devices() where !device.isLocal && (includingRevoked || device.state != .revoked) {
            result[device.id] = try await engine.visibleRecords(owner: device.id, collection: collection)
        }
        return result
    }

    /// Read with the Mac's bounds: two rows are enough to know a device
    /// holding more than its one quota record is ignored.
    public func quota() async throws -> [SyncViewQuotaAccount] {
        var records: [String: [SyncJSON]] = [:]
        for device in await engine.devices() where !device.isLocal && device.state != .revoked {
            try Task.checkCancellation()
            guard let rows = try await engine.visibleRecords(owner: device.id, collection: SyncCollection.quota, limit: 2,
                                                             maximumPayloadBytes: SyncCollection.quotaPayloadLimit)
            else { return [] }
            records[device.id] = rows
        }
        return SyncViewerPayloads.quota(records, now: wallSeconds())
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

    public func sessions() async throws -> [SyncViewSession] {
        SyncViewerPayloads.sessions(try await records(SyncCollection.session), now: wallSeconds())
    }

    public func usageDays() async throws -> [SyncViewUsageDay] {
        SyncViewerPayloads.usageDays(try await records(SyncCollection.usage, includingRevoked: true))
    }

    /// Presence other devices list. `sources` stays empty: a viewer reads no agent logs.
    public func announce(name: String, appVersion: String, platform: String = "ios") async throws {
        try await engine.sendHeartbeat(.object([
            "name": .string(name), "platform": .string(platform), "app_version": .string(appVersion),
            "time_zone": .string(TimeZone.current.identifier), "sleep": .bool(false), "sources": .object([:])
        ]))
    }

    private func stored(_ session: SyncViewSession) async throws -> SyncViewTranscript? {
        let needle = try SyncJSON.string(session.sessionID).encoded()
        let now = wallSeconds()
        var newest: SyncViewTranscript?
        for device in await engine.devices() where !device.isLocal && device.state != .revoked {
            for payload in try await engine.visibleRecords(owner: device.id, collection: SyncCollection.transcript,
                                                           containing: needle) {
                guard let body = SyncViewerPayloads.transcript(payload, device: device.id, now: now),
                      body.provider == session.provider, body.sessionID == session.sessionID,
                      // A copy older than the listed activity misses the newest turns: ask again.
                      body.activeAt >= session.activeAt,
                      newest.map({ $0.activeAt < body.activeAt }) ?? true else { continue }
                newest = body
            }
        }
        return newest
    }

    /// The shared copy when one has arrived; otherwise ask the device that
    /// listed the session and report what it answered so far. Calling again
    /// reuses the outstanding request until it expires.
    public func transcript(for session: SyncViewSession) async throws -> SyncViewTranscriptState {
        if let body = try await stored(session) {
            requests[session.id] = nil
            return .available(body)
        }
        guard let local = await engine.membership()?.device else { throw SyncProtocolError("not_configured") }
        let now = wallSeconds()
        if let pending = requests[session.id], pending.expires > now {
            let answers = try await engine.visibleRecords(owner: pending.target, collection: SyncCollection.request,
                                                          containing: Data(pending.nonce.utf8))
            switch SyncViewerPayloads.transcriptResponse(answers, nonce: pending.nonce, recipient: local, now: now) {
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
