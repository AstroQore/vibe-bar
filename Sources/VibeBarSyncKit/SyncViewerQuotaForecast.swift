import Foundation

/// The `quota-forecast` lanes other devices published, decoded and bounded
/// the way a Mac reads them: a device holding more than
/// `SyncQuotaForecast.maximumLanes` records contributes none, a lane that
/// fails validation is dropped, and two records naming the same lane cancel
/// each other out. Opaque on purpose: hand it back to
/// `SyncViewerPayloads.quotaForecast` together with a quota account.
public struct SyncViewQuotaForecastLanes: Sendable, Equatable {
    /// Lane id → lane, per publishing device id.
    package let byDevice: [String: [String: SyncQuotaForecast.Lane]]

    package init(byDevice: [String: [String: SyncQuotaForecast.Lane]]) {
        self.byDevice = byDevice
    }

    public static let empty = SyncViewQuotaForecastLanes(byDevice: [:])

    /// Accepted lanes across all devices, for diagnostics.
    public var laneCount: Int { byDevice.values.reduce(0) { $0 + $1.count } }

    /// Every device's lane for one quota account and bucket, merged into one
    /// time-ordered history: the latest read wins a sample slot, and the
    /// same completed window reported by two devices is one cycle.
    /// `now` is the viewer's wall time in Unix seconds; samples and
    /// completions after it, or older than the retention horizon, are left out.
    public func evidence(tool: ToolType, account: String, bucketID: String, now: Int64) -> DeviceSyncQuotaEvidence {
        let now = SyncViewerPayloads.clampedSeconds(now)
        let id = SyncQuotaForecast.laneID(tool: tool, account: account, bucket: bucketID)
        let lanes = byDevice.keys.sorted().compactMap { byDevice[$0]?[id] }
        return SyncQuotaForecast.Lane.merged(lanes, accountID: account, now: now)
    }
}

/// One synced bucket's forecast, computed by the same estimator and from the
/// same inputs a Mac uses for an account another device last read.
public struct SyncViewQuotaForecast: Sendable, Equatable {
    public let tool: ToolType
    /// The opaque per-workspace account tag the quota record carries.
    public let account: String
    /// The bucket as the Mac models it for this observation: the selected
    /// snapshot's percentage, reset, window and window state.
    public let bucket: QuotaBucket
    /// Sampling history and completed cycles merged from every device.
    public let evidence: DeviceSyncQuotaEvidence
    /// The instant the forecast describes: the selected snapshot's fetch
    /// time, not the viewer's clock, so every device shows one prediction.
    public let evaluatedAt: Date
    /// Nil when the bucket has no percentage, has not started, carries no
    /// reset or window, or its window has already ended.
    public private(set) var forecast: QuotaPaceForecast?

    public init(tool: ToolType, account: String, bucket: QuotaBucket, evidence: DeviceSyncQuotaEvidence,
                evaluatedAt: Date, forecast: QuotaPaceForecast?) {
        self.tool = tool
        self.account = account
        self.bucket = bucket
        self.evidence = evidence
        self.evaluatedAt = evaluatedAt
        self.forecast = forecast
    }

    func withoutPrediction() -> Self {
        var copy = self
        copy.forecast = nil
        return copy
    }
}

public extension SyncViewQuotaBucket {
    /// The bucket a Mac draws for this observation when it has no reading of
    /// its own: what `DeviceSyncQuotaSnapshot.overlay(on: nil, …)` produces.
    /// A bucket without a percentage gets an incomplete quantity, so it
    /// reports no percentage and no forecast.
    var quotaBucket: QuotaBucket {
        // The initialiser clamps a non-finite or out-of-range percentage.
        var bucket = QuotaBucket(id: id, title: title, shortLabel: shortLabel, usedPercent: usedPercent ?? 0,
                                 resetAt: resetAt, rawWindowSeconds: windowSeconds, groupTitle: groupTitle,
                                 hasRollingReset: hasRollingReset, shares: shares, notStarted: notStarted)
        if usedPercent == nil { bucket.quantity = QuotaQuantity(coverageComplete: false) }
        return bucket
    }
}

extension SyncViewerPayloads {
    /// A caller's wall time held to the instants the wire can carry, so the
    /// window arithmetic below never overflows.
    static func clampedSeconds(_ now: Int64) -> Int64 { min(max(now, 1), lastSecond) }
}

public extension SyncViewerPayloads {
    /// Decodes each device's `quota-forecast` records with the Mac's bounds.
    /// `records` maps a device id to that device's visible payloads, as
    /// `SyncViewer` reads them; `now` is the viewer's wall time.
    static func quotaForecastLanes(_ records: [String: [SyncJSON]], now: Int64) -> SyncViewQuotaForecastLanes {
        let now = clampedSeconds(now)
        var byDevice: [String: [String: SyncQuotaForecast.Lane]] = [:]
        for (device, rows) in records {
            var lanes: [String: SyncQuotaForecast.Lane] = [:]
            var duplicates: Set<String> = []
            if rows.count <= SyncQuotaForecast.maximumLanes {
                for row in rows {
                    guard let lane = SyncQuotaForecast.Lane(row, now: now),
                          !RetiredQuotaProviders.contains(lane.tool) else { continue }
                    if lanes.updateValue(lane, forKey: lane.id) != nil { duplicates.insert(lane.id) }
                }
            }
            for duplicate in duplicates { lanes.removeValue(forKey: duplicate) }
            if !lanes.isEmpty { byDevice[device] = lanes }
        }
        return SyncViewQuotaForecastLanes(byDevice: byDevice)
    }

    /// The forecast for one bucket of a synced account, by the rule a Mac
    /// applies to an account another device last read: the estimator runs at
    /// the snapshot's fetch time in the UTC calendar, on the merged lanes,
    /// and a window the viewer's clock has already seen end shows none.
    ///
    /// `activity` weights the forecast by when the person tends to work. A
    /// Mac with usage sync on derives it from all devices' deduplicated
    /// request detail, which a viewer does not index; with `.empty` the
    /// result equals a Mac's with usage sync off.
    /// `allowsPostResetGrace` keeps a bar's forecast for the three minutes
    /// after its reset while a fresh read is due, as the Mac's bars do.
    static func quotaForecast(account: SyncViewQuotaAccount, bucket: SyncViewQuotaBucket,
                              lanes: SyncViewQuotaForecastLanes, activity: QuotaActivityContext = .empty,
                              now: Date, allowsPostResetGrace: Bool = false) -> SyncViewQuotaForecast {
        let modeled = bucket.quotaBucket
        let wall = SyncQuotaWire.seconds(now) ?? 0
        let evidence = lanes.evidence(tool: account.tool, account: account.account, bucketID: bucket.id, now: wall)
        // A Mac never selects a snapshot dated after its own clock; a reading
        // from a device whose clock runs ahead gets no forecast here either.
        let expired = account.fetchedAt > now || modeled.resetAt.map {
            QuotaWindowEvaluation.date(resetAt: $0, now: now, allowsPostResetGrace: allowsPostResetGrace) == nil
        } ?? false
        let forecast = expired ? nil : QuotaPaceForecast.compute(
            bucket: modeled,
            observations: evidence.observations,
            cycles: evidence.cycles,
            activityHeatmap: activity.heatmap,
            dailyActivity: activity.dailyActivity,
            now: account.fetchedAt,
            calendar: QuotaActivityContext.synchronizedCalendar,
            allowsPostResetGrace: allowsPostResetGrace
        )
        return SyncViewQuotaForecast(tool: account.tool, account: account.account, bucket: modeled, evidence: evidence,
                                     evaluatedAt: account.fetchedAt, forecast: forecast)
    }
}
