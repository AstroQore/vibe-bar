import Foundation

/// Persists subscription cycles and the evidence needed to settle an early boundary.
public actor SubscriptionHistoryStore {
    public static let shared = SubscriptionHistoryStore()

    private struct FeatureObservation: Codable {
        var sample: ChatGPTChatAllowanceSample
        var plan: String?
        var identity: String?
    }

    private struct PendingReset: Codable {
        var details: QuotaResetDetails
        var next: SubscriptionWindowSample
        var credit: ResetCreditEvent?
        /// A drop below the provider threshold can still acquire a receipt
        /// from the following inventory read.
        var needsCredit: Bool?
        /// At most one intermediate anchor when two decisive transitions
        /// arrive before either can be corroborated by a second read.
        var preceding: [PendingReset]?
        var alternativeClock: SubscriptionWindowSample?
    }

    private struct OldStateRead: Codable {
        var first: Date
        var last: Date
    }

    private struct Storage: Codable {
        var rollbackReads: [SubscriptionHistoryKey: OldStateRead]?
        var reusableCredits: [SubscriptionHistoryKey: ResetCreditEvent]?
        var pendingResets: [SubscriptionHistoryKey: PendingReset]?
        var boundaryRepairVersion: Int?

        var schemaVersion: Int
        var legacyTimelineImported: Bool
        /// One-time repair pass for reset transitions that older builds missed
        /// because they required a five-point usage drop. Optional keeps
        /// schema-v2 files backward compatible.
        var resetSignalRepairVersion: Int?
        /// Coalesce Antigravity cycles split by same-deadline usage jitter.
        var antigravityRefillRepairVersion: Int?
        /// One-time backfill for lanes that only became eligible once
        /// `supportedTools` grew. Separate from the two flags above because
        /// those record work that has already run to completion; this one
        /// records which *providers* have been reached into the retained fill
        /// timeline for. Optional keeps older files decodable.
        var promotedProviderBackfillVersion: Int?
        var samples: [SubscriptionWindowSample]
        /// Reset credits spent, per account. The key predates other
        /// providers' credits; older builds read it as Codex receipts, so
        /// only spent credits go here.
        var redemptions: [QuotaResetRedemption]?
        /// Reset credits received (Codex publishes grants). Separate so an
        /// older build never reads a grant as a spent credit.
        var resetCreditGrants: [QuotaResetRedemption]?
        /// Last per-credit inventory per account id, for inferring spent
        /// credits on providers without receipts (Claude, Grok).
        var resetCreditInventories: [String: ResetCreditInventory]?
        var featureObservations: [String: FeatureObservation]?
        var featureResets: [SubscriptionWindowSample]?

        init(
            schemaVersion: Int = SubscriptionHistoryStore.storageSchemaVersion,
            legacyTimelineImported: Bool = false,
            resetSignalRepairVersion: Int? = nil,
            promotedProviderBackfillVersion: Int? = nil,
            samples: [SubscriptionWindowSample] = []
        ) {
            self.schemaVersion = schemaVersion
            self.legacyTimelineImported = legacyTimelineImported
            self.resetSignalRepairVersion = resetSignalRepairVersion
            self.promotedProviderBackfillVersion = promotedProviderBackfillVersion
            self.samples = samples
        }
    }

    private struct VersionHeader: Decodable { let schemaVersion: Int }
    private enum StorageError: Error { case newerSchema }

    private let fileURL: URL
    /// Last-good protection: completed cycles and reset-credit receipts are
    /// inferred once, from observations that are gone afterwards.
    private var stateFile: LastGoodStateFile
    /// The primary cannot safely be replaced. Observations can still update
    /// memory for this launch, starting from a usable backup if available.
    private var isFileUnreadable = false
    private var cachedStorage: Storage?
    /// Positions in `cachedStorage.samples`, keyed by account + bucket.
    ///
    /// Retention is commonly unlimited, so the array only ever grows — a
    /// couple of months of five core providers is already ~900 samples — and
    /// both hot paths used to walk all of it: `observe` once per bucket
    /// (~30 buckets per refresh) and `samples` once per bucket on every
    /// popover render. `nil` means "not built yet"; anything that reshuffles
    /// the array clears it and the next reader rebuilds one.
    private var cachedIndex: [SubscriptionHistoryKey: [Int]]?
    private var lastSavedAt: Date?
    private var pendingFlushTask: Task<Void, Never>?
    private var pendingStorage: Storage?

    private static let deadlineTolerance: TimeInterval = 120
    private static let earlyLead: TimeInterval = 30 * 60
    static let rollbackGrace: TimeInterval = 45 * 60
    private static let confirmationDelay: TimeInterval = 60
    private static let idle = 0.5
    private static let currentBoundaryRepairVersion = 2

    private static let storageSchemaVersion = 2
    private static let saveThrottleInterval: TimeInterval = 30
    private static let maxFileBytes = 16 * 1024 * 1024
    private static let currentResetSignalRepairVersion = 1
    private static let currentAntigravityRefillRepairVersion = 1
    /// Bump when a provider joins `supportedTools` after users already have
    /// history on disk, and list its tools under the new version below.
    private static let currentPromotedProviderBackfillVersion = 1
    /// Which lanes each backfill version has to recover from the retained
    /// fill timeline. Version 1 is Cursor: it was promoted out of the Misc
    /// page into the SpaceXAI family, but `supportedTools` was a hand-written
    /// literal that did not follow, so every Cursor cycle since the promotion
    /// was discarded here while `UsageFillTimelineStore` — whose own list did
    /// include Cursor — kept recording the observations behind it.
    private static let promotedProviderBackfillTools: [Int: Set<ToolType>] = [
        1: [.cursor]
    ]
    /// How early is early, and how close a new reset has to be to count as
    /// restarted or unchanged. A tenth of the window on each side: wide enough
    /// to absorb the minute or two a provider takes to publish a new boundary,
    /// narrow enough that a genuinely different schedule does not slip
    /// through. Shared with the Rust client, which classifies identically.
    private static let resetToleranceFraction = 0.10
    private static let strongResetAdvanceFraction = 0.10
    private static let weakResetAdvanceFraction = 0.01
    private static let minimumStrongUsageDrop = 0.5
    private static let minimumWeakUsageDrop = 0.25
    /// Every provider that gets a dedicated card, derived rather than listed.
    ///
    /// The literal this replaced is what hid Cursor's reset history: Cursor
    /// became a dedicated-card member of the SpaceXAI family and nobody
    /// remembered this set, so its cards said "Waiting for the first quota
    /// observation" while the fill timeline quietly banked hundreds of
    /// observations of the same buckets. Deriving it means the next promotion
    /// cannot repeat that. `UsageFillTimelineStore` and
    /// `UsageForecastTimelineStore` cover exactly the same providers.
    private static let supportedTools = Set(ToolType.dedicatedCardProviders)

    public init(fileURL: URL = SubscriptionHistoryStore.defaultFileURL()) {
        self.fileURL = fileURL
        self.stateFile = LastGoodStateFile(url: fileURL, maxBytes: Self.maxFileBytes)
    }

    public static func defaultFileURL() -> URL {
        try? VibeBarLocalStore.ensureBaseDirectory()
        return VibeBarLocalStore.subscriptionHistoryURL
    }

    // MARK: - Public API

    public func observe(
        _ quota: AccountQuota,
        now: Date = Date(),
        retentionDays: Int = CostDataSettings.defaultRetentionDays
    ) {
        guard Self.supportedTools.contains(quota.tool) else { return }

        var (storage, index) = loadIndexed()
        var dirty = false
        var boundaryChanged = false
        if observeFeatures(quota, now: now, storage: &storage) { dirty = true }
        let priorReceipts = storage.redemptions
        if recordResetCredits(quota, now: now, storage: &storage, index: index) { dirty = true }
        let receipts = (storage.redemptions ?? []).filter { $0.accountId == quota.accountId }.map(\.credit)
        for bucket in quota.buckets where bucket.supportsForecast && bucket.usedPercent.isFinite {
            let key = SubscriptionHistoryKey(accountId: quota.accountId, bucketId: bucket.id)
            let positions = index[key] ?? []
            let used = clamp(bucket.usedPercent)
            guard let currentIndex = positions.last(where: { !storage.samples[$0].isCompleted }) else {
                guard let resetAt = bucket.resetAt, !bucket.hasRollingReset,
                      positions.last.map({ storage.samples[$0].lastSeenAt < now }) ?? true else { continue }
                index[key, default: []].append(storage.samples.count)
                storage.samples.append(makeCurrentSample(quota: quota, bucket: bucket, used: used, resetAt: resetAt, now: now))
                dirty = true
                continue
            }
            var current = storage.samples[currentIndex]
            let deadline = bucket.resetAt
            guard now > current.lastSeenAt,
                  storage.rollbackReads?[key].map({ now > $0.last }) ?? true else { continue }

            // An old cached window must persist across reads before it can
            // revoke a boundary. Old-state observations belong to its side.
            if let priorIndex = positions.last(where: { storage.samples[$0].isCompleted }),
               let details = storage.samples[priorIndex].resetDetails,
               let confirmed = storage.samples[priorIndex].resetConfirmedAt,
               let oldDeadline = details.previousResetAt,
               now >= confirmed, now.timeIntervalSince(confirmed) <= Self.rollbackGrace,
               !Self.deadlinesMatch(oldDeadline, details.nextResetAt),
               Self.matchesOldState(details, used: used, deadline: deadline) {
                let probe = storage.rollbackReads?[key]
                if let probe, now.timeIntervalSince(probe.first) >= Self.confirmationDelay {
                    var prior = storage.samples[priorIndex]
                    if let date = prior.creditRedemptionDate,
                       let credit = receipts.first(where: { $0.id == prior.creditResetID || $0.occurredAt == date }) {
                        storage.reusableCredits = storage.reusableCredits ?? [:]
                        storage.reusableCredits?[key] = credit
                    }
                    if let tentative = storage.pendingResets?.removeValue(forKey: key) {
                        if let preceding = tentative.preceding?.first {
                            Self.mergeObservations(preceding.next, into: &current)
                        }
                        Self.mergeObservations(tentative.next, into: &current)
                    }
                    Self.mergeObservations(current, into: &prior)
                    prior.windowEnd = oldDeadline
                    prior.completedAt = nil
                    prior.completionReason = nil
                    prior.resetKind = nil
                    prior.resetDetails = nil
                    prior.resetConfirmedAt = nil
                    prior.intervalSeconds = nil
                    prior.creditResetAt = nil
                    prior.creditResetID = nil
                    prior.creditResetInferred = nil
                    Self.accumulate(used, now: now, in: &prior)
                    storage.samples[currentIndex] = prior
                    storage.samples.remove(at: priorIndex)
                    storage.rollbackReads?.removeValue(forKey: key)
                    index = Self.buildIndex(storage.samples)
                } else {
                    storage.rollbackReads = storage.rollbackReads ?? [:]
                    storage.rollbackReads?[key] = OldStateRead(first: probe?.first ?? now, last: now)
                    storage.samples[priorIndex].observationCount += 1
                    storage.samples[priorIndex].peakUsedPercent = max(storage.samples[priorIndex].peakUsedPercent, used)
                }
                dirty = true
                boundaryChanged = true
                continue
            }
            if storage.rollbackReads?.removeValue(forKey: key) != nil { boundaryChanged = true }

            let seconds = bucket.rawWindowSeconds ?? current.rawWindowSeconds
            if var pending = storage.pendingResets?[key] {
                guard now > pending.next.lastSeenAt,
                      pending.alternativeClock.map({ now > $0.lastSeenAt }) ?? true else { continue }
                if let preceding = pending.preceding?.first,
                   !Self.matchesOldState(preceding.details, used: used, deadline: deadline),
                   Self.matchesNewState(preceding, used: used, deadline: deadline, now: now) {
                    // The last candidate bounced back to the intermediate
                    // anchor. The next read can still confirm that anchor.
                    pending = preceding
                }
                let matchesOld = Self.matchesOldState(pending.details, used: used, deadline: deadline)
                if !matchesOld && Self.matchesNewState(pending, used: used, deadline: deadline, now: now) {
                    if pending.credit == nil {
                        let preceding = pending.preceding?.first
                        let eligible = receipts.filter { $0.id != preceding?.credit?.id }
                        pending.credit = Self.availableCredit(eligible, samples: storage.samples, positions: positions,
                            current: preceding?.next ?? current, now: pending.next.firstSeenAt)
                            ?? Self.lateCredit(eligible, samples: storage.samples, positions: positions,
                                bucketId: bucket.id, boundary: pending.next.firstSeenAt, now: now)
                    }
                    if pending.needsCredit != true || pending.credit != nil {
                        // First use can pin a later deadline after an idle reset.
                        if let deadline, pending.details.nextResetAt == nil
                            || (pending.next.peakUsedPercent <= Self.idle && !Self.deadlinesMatch(deadline, pending.next.windowEnd)) {
                            Self.anchor(&pending.next, to: deadline, seconds: seconds)
                            if pending.details.nextResetAt == nil { pending.details.nextResetAt = deadline }
                        }
                        pending.alternativeClock = nil
                        Self.accumulate(used, now: now, in: &pending.next)
                        if now.timeIntervalSince(pending.next.firstSeenAt) >= Self.confirmationDelay {
                            var closingIndex = currentIndex
                            if let preceding = pending.preceding?.first {
                                Self.close(&current, details: preceding.details, at: preceding.next.firstSeenAt,
                                           reason: .refillDetected, credit: preceding.credit, confirmedAt: now,
                                           samples: storage.samples, positions: positions)
                                storage.samples[currentIndex] = current
                                closingIndex = storage.samples.count
                                index[key, default: []].append(closingIndex)
                                current = preceding.next
                                storage.samples.append(current)
                            }
                            Self.close(&current, details: pending.details, at: pending.next.firstSeenAt,
                                       reason: .refillDetected, credit: pending.credit, confirmedAt: now,
                                       samples: storage.samples, positions: index[key] ?? positions)
                            storage.samples[closingIndex] = current
                            if pending.details.nextResetAt != nil {
                                index[key, default: []].append(storage.samples.count)
                                storage.samples.append(pending.next)
                            }
                            storage.pendingResets?.removeValue(forKey: key)
                            storage.reusableCredits?.removeValue(forKey: key)
                        } else {
                            storage.pendingResets?[key] = pending
                        }
                        dirty = true
                        boundaryChanged = true
                        continue
                    }
                }
                if !matchesOld, pending.preceding == nil, pending.needsCredit != true, let deadline,
                   let pendingDeadline = pending.details.nextResetAt,
                   !Self.deadlinesMatch(pending.details.previousResetAt, pendingDeadline),
                   deadline.timeIntervalSince(pendingDeadline) > Self.earlyLead, now < pendingDeadline,
                   now.timeIntervalSince(pending.next.firstSeenAt) >= Self.confirmationDelay,
                   Self.isMaterialRefill(tool: current.tool, previous: pending.next.lastUsedPercent,
                                         peak: pending.next.peakUsedPercent, current: used) {
                    let details = Self.resetDetails(pending.next, quota: quota, used: used, deadline: deadline, now: now)
                    let next = makeCurrentSample(quota: quota, bucket: bucket, used: used, resetAt: deadline, now: now)
                    storage.pendingResets?[key] = PendingReset(details: details, next: next, credit: nil,
                                                               preceding: [pending])
                    dirty = true
                    boundaryChanged = true
                    continue
                }
                let hadMoved = !Self.deadlinesMatch(pending.details.previousResetAt, pending.details.nextResetAt)
                var alternative: SubscriptionWindowSample?
                if !matchesOld, hadMoved, now < pending.next.windowEnd {
                    // Missing clock data, or an old deadline without the old
                    // usage, does not refute a moved-anchor candidate. A third
                    // deadline must hold before it can supersede the candidate.
                    if let deadline, deadline > now,
                       !Self.deadlinesMatch(deadline, pending.details.previousResetAt) {
                        if var observed = pending.alternativeClock, Self.deadlinesMatch(deadline, observed.windowEnd) {
                            if now.timeIntervalSince(observed.firstSeenAt) >= Self.confirmationDelay {
                                alternative = observed
                            } else {
                                Self.accumulate(used, now: now, in: &observed)
                                pending.alternativeClock = observed
                            }
                        } else {
                            pending.alternativeClock = makeCurrentSample(quota: quota, bucket: bucket, used: used,
                                                                         resetAt: deadline, now: now)
                        }
                    } else {
                        pending.alternativeClock = nil
                    }
                    if alternative == nil {
                        storage.pendingResets?[key] = pending
                        dirty = true
                        boundaryChanged = true
                        continue
                    }
                }
                if let preceding = pending.preceding?.first {
                    Self.mergeObservations(preceding.next, into: &current)
                }
                if let credit = pending.credit ?? pending.preceding?.first?.credit {
                    storage.reusableCredits = storage.reusableCredits ?? [:]
                    storage.reusableCredits?[key] = credit
                }
                Self.mergeObservations(pending.next, into: &current)
                if let alternative { Self.mergeObservations(alternative, into: &current) }
                if matchesOld {
                    current.lastUsedPercent = pending.details.previousUsedPercent
                } else if hadMoved, let deadline, deadline > current.windowEnd {
                    // A superseded candidate must not leave a deadline that
                    // would manufacture a scheduled reset when it expires.
                    Self.anchor(&current, to: deadline, seconds: seconds)
                }
                storage.pendingResets?.removeValue(forKey: key)
                boundaryChanged = true
            }

            let advance = deadline?.timeIntervalSince(current.windowEnd) ?? 0
            let moved = advance > Self.deadlineTolerance
            let fullWindow = Self.isFullWindow(deadline, at: now, seconds: seconds)
            let lead = current.windowEnd.timeIntervalSince(now)
            let wasIdle = current.peakUsedPercent <= Self.idle
            let zeroAtBoundary = !wasIdle && used <= Self.idle && (deadline == nil || moved)
                && lead <= Self.earlyLead
            if wasIdle && (used > Self.idle || deadline == nil || fullWindow || bucket.hasRollingReset) {
                if let deadline, used > Self.idle || moved {
                    Self.anchor(&current, to: deadline, seconds: seconds)
                }
            } else if zeroAtBoundary || (lead <= 0 && moved) {
                let details = Self.resetDetails(current, quota: quota, used: used, deadline: deadline, now: now)
                let gap = current.rawWindowSeconds.flatMap { oldSeconds in
                    seconds.map { newSeconds in
                        oldSeconds > 0 && newSeconds > 0
                            && advance >= Double(oldSeconds) + Double(newSeconds) - Self.deadlineTolerance
                            && -lead >= Double(oldSeconds) - Self.deadlineTolerance
                    }
                } ?? false
                let boundary = gap ? current.windowEnd : now
                Self.close(&current, details: details, at: boundary, reason: .scheduledReset,
                           samples: storage.samples, positions: positions)
                current.hasObservationGap = gap ? true : nil
                if gap { current.intervalSeconds = nil }
                storage.samples[currentIndex] = current
                storage.reusableCredits?.removeValue(forKey: key)
                if let deadline, !bucket.hasRollingReset {
                    index[key, default: []].append(storage.samples.count)
                    storage.samples.append(makeCurrentSample(quota: quota, bucket: bucket, used: used, resetAt: deadline, now: now))
                }
                dirty = true
                boundaryChanged = true
                continue
            } else if lead > 0, !bucket.hasRollingReset, used < current.lastUsedPercent {
                let unused = Self.unusedCredits(receipts, samples: storage.samples, positions: positions)
                let reusable = storage.reusableCredits?[key]
                let retainedCredit = reusable.flatMap { credit in
                    now.timeIntervalSince(credit.occurredAt) <= Self.wideCreditMatchWindow
                        ? unused.first(where: { $0.id == credit.id }) : nil
                }
                let matchedCredit = Self.availableCredit(unused, current: current, now: now) ?? retainedCredit
                let lostDeadline = deadline == nil && used <= Self.idle && !wasIdle
                let materialDrop = Self.isMaterialRefill(tool: current.tool, previous: current.lastUsedPercent,
                                                           peak: current.peakUsedPercent, current: used)
                let newAnchor = (moved && (advance > Self.earlyLead || (fullWindow && materialDrop))) || lostDeadline
                let decisive = Self.deadlinesMatch(current.windowEnd, deadline) && materialDrop
                let awaitingInventory = storage.resetCreditInventories?[quota.accountId]?.tokens.contains {
                    $0.remaining > 0 && ($0.clears?.contains(bucket.id) ?? true)
                } == true && current.lastUsedPercent - used >= Self.minimumStrongUsageDrop
                if matchedCredit != nil || newAnchor || decisive || awaitingInventory {
                    let nextDeadline = moved ? deadline ?? current.windowEnd : current.windowEnd
                    let details = Self.resetDetails(current, quota: quota, used: used, deadline: lostDeadline ? nil : nextDeadline, now: now)
                    let next = makeCurrentSample(quota: quota, bucket: bucket, used: used, resetAt: nextDeadline, now: now)
                    if storage.pendingResets == nil { storage.pendingResets = [:] }
                    storage.pendingResets?[key] = PendingReset(details: details, next: next, credit: matchedCredit,
                                                               needsCredit: !newAnchor && !decisive && matchedCredit == nil)
                    dirty = true
                    boundaryChanged = true
                    continue
                }
                if let deadline, moved { Self.anchor(&current, to: deadline, seconds: seconds) }
            } else if let deadline, !bucket.hasRollingReset, moved ||
                        (advance < -Self.deadlineTolerance && advance >= -Self.earlyLead && deadline > now) {
                // Ordinary deadline edits are accepted before an expiry can
                // make the old nominal time look like a scheduled reset.
                Self.anchor(&current, to: deadline, seconds: seconds)
            }
            current.rawWindowSeconds = seconds
            Self.accumulate(used, now: now, in: &current)
            storage.samples[currentIndex] = current
            dirty = true
        }
        if storage.redemptions != priorReceipts, attachResetCredits(receipts, accountId: quota.accountId, storage: &storage, index: index) {
            dirty = true
            boundaryChanged = true
        }
        guard dirty else { return }
        // Pruning renumbers everything left; anything else kept the index in
        // step above and can hand it straight back.
        let pruned = pruneInPlace(&storage, retentionDays: retentionDays, now: now)
        save(storage, index: pruned ? nil : index, immediately: boundaryChanged)
    }

    /// One-time best-effort migration from the old hourly fill timeline.
    /// Material downward jumps and proportional reset-time advances become
    /// completed cycles; ordinary samples are intentionally discarded so the
    /// new chart starts truthful.
    public func importLegacyTimeline(
        _ points: [FillTimelinePoint],
        retentionDays: Int = CostDataSettings.defaultRetentionDays
    ) {
        var storage = load()
        let needsLegacyImport = !storage.legacyTimelineImported
        let needsResetSignalRepair = (storage.resetSignalRepairVersion ?? 0)
            < Self.currentResetSignalRepairVersion
        let backfillTools = Self.promotedProviderBackfillTools(
            after: storage.promotedProviderBackfillVersion ?? 0
        )
        let needsPromotedBackfill = (storage.promotedProviderBackfillVersion ?? 0)
            < Self.currentPromotedProviderBackfillVersion
        let needsAntigravityRefillRepair = (storage.antigravityRefillRepairVersion ?? 0)
            < Self.currentAntigravityRefillRepairVersion
        let needsClassification = storage.samples.contains {
            $0.isCompleted && $0.resetKind == nil && !RetiredQuotaProviders.contains($0.tool)
        }
        let needsTimelineWork = needsLegacyImport || needsResetSignalRepair
            || needsPromotedBackfill || needsClassification

        if needsLegacyImport {
            storage.legacyTimelineImported = true
            importMaterialRefills(points, into: &storage)
        }

        if needsResetSignalRepair {
            repairMissedResetSignals(points, in: &storage)
            storage.resetSignalRepairVersion = Self.currentResetSignalRepairVersion
        }

        if needsPromotedBackfill {
            // Existing installs already carry `legacyTimelineImported: true`
            // and a current `resetSignalRepairVersion`, so the two passes
            // above will never run again — and neither of them ever saw a
            // Cursor point, because the whitelist they filter on excluded it.
            // Replay them for the newly eligible lanes only, in the same
            // order a fresh install runs them, so the refill pass lays down
            // the obvious cycles and the reset-signal pass fills in the
            // low-utilization ones without duplicating them.
            //
            // Skipped where the full pass has just run in this very call:
            // `supportedTools` now includes the promoted lanes, so a fresh
            // install has already covered them and a second, narrower pass
            // would append the same cycles twice.
            //
            // Narrowed to the promoted lanes' own points first: the timeline
            // is tens of thousands of rows across every provider, and grouping
            // all of them to then throw away everything but Cursor made a
            // launch-time pass out of a few hundred rows' work.
            if !backfillTools.isEmpty {
                let owned = points.filter { backfillTools.contains($0.tool) }
                if !needsLegacyImport {
                    importMaterialRefills(
                        owned, into: &storage,
                        limitedTo: backfillTools, skippingExisting: true
                    )
                }
                if !needsResetSignalRepair {
                    repairMissedResetSignals(owned, in: &storage, limitedTo: backfillTools)
                }
            }
            storage.promotedProviderBackfillVersion = Self.currentPromotedProviderBackfillVersion
        }
        // Cycles finished before the app classified refills carry no answer.
        // Cheap to fill in, and worth doing rather than waiting: the chart
        // shows twelve cycles, which on a weekly bucket is three months of
        // going without.
        //
        // Gated on the samples themselves rather than on
        // `resetSignalRepairVersion`. That number also gates
        // `repairMissedResetSignals`, so bumping it to reach this pass would
        // re-run a migration that had already finished — and a pass that knows
        // from its own data whether there is anything to do needs no version
        // at all.
        if needsTimelineWork {
            classifyStoredResets(points, in: &storage)
        }
        // Version 1 can also come from a development build. Recheck the
        // remaining evidence and write only if the repair changed a sample.
        let repaired = !isFileUnreadable && Self.repairAntigravityRefills(in: &storage.samples)
        if needsAntigravityRefillRepair && !isFileUnreadable {
            storage.antigravityRefillRepairVersion = Self.currentAntigravityRefillRepairVersion
        }
        let needsBoundaryRepair = !isFileUnreadable
            && (storage.boundaryRepairVersion ?? 0) < Self.currentBoundaryRepairVersion
        if needsBoundaryRepair {
            let index = Self.buildIndex(storage.samples)
            let byAccount = Dictionary(grouping: storage.redemptions ?? [], by: \.accountId)
            for (accountId, redemptions) in byAccount {
                _ = attachResetCredits(redemptions.map(\.credit), accountId: accountId, storage: &storage, index: index)
            }
            Self.repairRepeatedBoundaries(in: &storage.samples)
            storage.boundaryRepairVersion = Self.currentBoundaryRepairVersion
        }
        guard needsTimelineWork || needsAntigravityRefillRepair || repaired || needsBoundaryRepair else { return }
        pruneInPlace(&storage, retentionDays: retentionDays, now: Date())
        save(storage, immediately: needsBoundaryRepair)
    }

    private static func repairRepeatedBoundaries(in samples: inout [SubscriptionWindowSample]) {
        let lanes = buildIndex(samples)
        var removed: Set<Int> = []
        for lane in lanes.values {
            let ordered = lane.sorted { samples[$0].firstSeenAt < samples[$1].firstSeenAt }
            var firstBoundary: Int?
            var tinyFragments: [Int] = []
            var previousEnd: Date?
            var repaired = false
            var survivors: [Int] = []
            var originalSuccessors: [SubscriptionWindowSample] = []
            for (offset, index) in ordered.enumerated() {
                let sample = samples[index]
                let early = sample.completionReason == .refillDetected && sample.refilledEarly
                if early, sample.creditRedemptionDate == nil, sample.resetConfirmedAt == nil,
                   offset + 1 < ordered.count, let details = sample.resetDetails {
                    if let firstBoundary, let first = samples[firstBoundary].resetDetails,
                       let firstTime = samples[firstBoundary].completedAt, let time = sample.completedAt,
                       time >= firstTime, time.timeIntervalSince(firstTime) <= rollbackGrace {
                        let sameOldAnchor = deadlinesMatch(first.previousResetAt, details.previousResetAt)
                        let sparseOldAnchor = sample.observationCount <= 3
                            && details.previousResetAt.flatMap { old in
                                first.previousResetAt.map { abs(old.timeIntervalSince($0)) <= closeCreditMatchWindow }
                            } == true
                            && !deadlinesMatch(details.previousResetAt, first.nextResetAt)
                            && abs(first.previousUsedPercent - details.previousUsedPercent) <= idle
                        let separateOldAnchor = !deadlinesMatch(first.previousResetAt, first.nextResetAt)
                        if separateOldAnchor && (sparseOldAnchor || (sameOldAnchor &&
                            matchesOldState(first, used: details.previousUsedPercent, deadline: details.previousResetAt))) {
                            // The fragment contains old-state usage observed
                            // after the boundary. Preserve the predecessor's
                            // transition timestamps and last pre-reset read.
                            samples[firstBoundary].peakUsedPercent = max(samples[firstBoundary].peakUsedPercent, sample.peakUsedPercent)
                            samples[firstBoundary].observationCount += sample.observationCount
                            removed.insert(index)
                            repaired = true
                            continue
                        }
                    }
                    if sample.resetKind == .earlyClockUnchanged, sample.peakUsedPercent <= 1,
                       deadlinesMatch(details.previousResetAt, details.nextResetAt),
                       details.previousUsedPercent <= 1, details.nextUsedPercent <= idle {
                        tinyFragments.append(index)
                        removed.insert(index)
                        repaired = true
                        continue
                    }
                }
                for fragment in tinyFragments {
                    mergeObservations(samples[fragment], into: &samples[index])
                }
                tinyFragments.removeAll()
                survivors.append(index)
                originalSuccessors.append(sample)
                firstBoundary = early ? index : nil
                if let completedAt = sample.completedAt,
                   !AntigravityRefillEvidence.isUncorroboratedStoredRefill(sample) {
                    if repaired && sample.hasObservationGap != true {
                        samples[index].intervalSeconds = previousEnd.map { completedAt.timeIntervalSince($0) }
                    }
                    repaired = false
                    previousEnd = completedAt
                }
            }
            for (offset, index) in survivors.enumerated() {
                let sample = samples[index]
                guard sample.refilledEarly, let boundary = sample.completedAt, sample.resetConfirmedAt == nil,
                      !AntigravityRefillEvidence.isUncorroboratedStoredRefill(sample),
                      !AntigravityRefillEvidence.isLowUsageLegacyRefill(sample) else { continue }
                if sample.creditRedemptionDate != nil {
                    samples[index].resetConfirmedAt = boundary
                } else if offset + 1 < survivors.count {
                    let next = originalSuccessors[offset + 1]
                    let anchor = next.resetDetails?.previousResetAt ?? next.windowEnd
                    let returnedToOldAnchor = sample.resetDetails.map {
                        !deadlinesMatch($0.previousResetAt, $0.nextResetAt)
                            && deadlinesMatch($0.previousResetAt, anchor)
                    } ?? false
                    if !returnedToOldAnchor, next.observationCount >= 2,
                       next.lastSeenAt.timeIntervalSince(max(boundary, next.firstSeenAt)) >= confirmationDelay {
                        samples[index].resetConfirmedAt = next.lastSeenAt
                    }
                }
            }
        }
        if !removed.isEmpty {
            samples = samples.enumerated().compactMap { removed.contains($0.offset) ? nil : $0.element }
        }
    }

    private static func repairAntigravityRefills(in samples: inout [SubscriptionWindowSample]) -> Bool {
        guard samples.contains(where: {
            AntigravityRefillEvidence.isUncorroboratedStoredRefill($0)
                || AntigravityRefillEvidence.isLowUsageLegacyRefill($0)
        }) else { return false }

        let lanes = Dictionary(grouping: samples.indices.filter { samples[$0].tool == .antigravity }) { index in
            SubscriptionHistoryKey(accountId: samples[index].accountId, bucketId: samples[index].bucketId)
        }
        var removed: Set<Int> = []
        var changed = false
        for lane in lanes.values {
            let ordered = lane.sorted { samples[$0].firstSeenAt < samples[$1].firstSeenAt }
            var nextSurvivor: Int?
            // Compare with the surviving window so a merge cannot leave a
            // newly eligible pair for the next repair pass.
            for index in ordered.reversed() {
                let sample = samples[index]
                if let nextIndex = nextSurvivor, canMergeAntigravityFragment(sample, into: samples[nextIndex]) {
                    var next = samples[nextIndex]
                    next.firstSeenAt = sample.firstSeenAt
                    if sample.lastSeenAt > next.lastSeenAt {
                        next.lastSeenAt = sample.lastSeenAt
                        next.lastUsedPercent = sample.lastUsedPercent
                    }
                    next.peakUsedPercent = max(sample.peakUsedPercent, next.peakUsedPercent)
                    next.observationCount += sample.observationCount
                    samples[nextIndex] = next
                    removed.insert(index)
                    changed = true
                } else {
                    nextSurvivor = index
                }
            }

            var lastCompletion: Date?
            var repairInterval = false
            for index in ordered {
                let sample = samples[index]
                guard let completedAt = sample.completedAt else { continue }
                if removed.contains(index) || AntigravityRefillEvidence.isUncorroboratedStoredRefill(sample) {
                    repairInterval = true
                    continue
                }
                if repairInterval {
                    let interval = lastCompletion.map { completedAt.timeIntervalSince($0) }
                    if sample.intervalSeconds != interval {
                        samples[index].intervalSeconds = interval
                        changed = true
                    }
                    repairInterval = false
                }
                lastCompletion = completedAt
            }
        }
        if !removed.isEmpty {
            samples = samples.enumerated().compactMap { removed.contains($0.offset) ? nil : $0.element }
        }
        return changed
    }

    private static func canMergeAntigravityFragment(
        _ sample: SubscriptionWindowSample, into next: SubscriptionWindowSample
    ) -> Bool {
        guard let completedAt = sample.completedAt, completedAt <= next.firstSeenAt,
              let seconds = sample.rawWindowSeconds, seconds == next.rawWindowSeconds, seconds > 0,
              let start = sample.windowStart, let nextStart = next.windowStart,
              AntigravityRefillEvidence.isSameNominalBoundary(start, nextStart)
        else { return false }

        let deadline: Date?
        if AntigravityRefillEvidence.isUncorroboratedStoredRefill(sample) {
            deadline = sample.resetDetails?.nextResetAt
        } else if AntigravityRefillEvidence.isLowUsageLegacyRefill(sample) {
            deadline = start.addingTimeInterval(TimeInterval(seconds))
        } else {
            return false
        }
        let nextDeadline = next.isCompleted
            ? (next.resetDetails?.previousResetAt ?? nextStart.addingTimeInterval(TimeInterval(seconds)))
            : next.windowEnd
        return AntigravityRefillEvidence.isSameNominalBoundary(deadline, nextDeadline)
    }

    /// A ChatGPT Chat feature-allowance cycle whose usage never rose above
    /// zero, open or closed.
    static func isUntouchedFeatureCycle(_ sample: SubscriptionWindowSample) -> Bool {
        sample.tool == .chatgptChat
            && (sample.bucketId == "image_gen" || sample.bucketId == "deep_research")
            && sample.peakUsedPercent <= 0
    }

    /// Lanes still owed a backfill, for a file stamped with `storedVersion`.
    ///
    /// The union of every version above the stored one, so a user who skips
    /// a release is not skipped along with it.
    private static func promotedProviderBackfillTools(
        after storedVersion: Int
    ) -> Set<ToolType> {
        guard storedVersion < currentPromotedProviderBackfillVersion else { return [] }
        var tools: Set<ToolType> = []
        for version in (storedVersion + 1)...currentPromotedProviderBackfillVersion {
            tools.formUnion(promotedProviderBackfillTools[version] ?? [])
        }
        // A lane that has since been demoted out of `supportedTools` would
        // import cycles nothing will ever display or extend.
        return tools.intersection(supportedTools)
    }

    /// `skippingExisting` is for the backfill, which runs against a store
    /// that already holds history rather than an empty one. Two clients share
    /// this file (AGENTS.md § 11) and the older one drops a version key it
    /// does not know, so the flag alone cannot be the only thing standing
    /// between a re-run and a doubled chart — a cycle already recorded near
    /// this refill is left alone on its own evidence.
    private func importMaterialRefills(
        _ points: [FillTimelinePoint],
        into storage: inout Storage,
        limitedTo tools: Set<ToolType>? = nil,
        skippingExisting: Bool = false
    ) {
        let eligible = tools ?? Self.supportedTools
        let grouped = Dictionary(grouping: points) {
            SubscriptionHistoryKey(accountId: $0.accountId, bucketId: $0.bucketId)
        }
        for (_, rawPoints) in grouped {
            let sorted = rawPoints.sorted { $0.sampledAt < $1.sampledAt }
            guard let first = sorted.first, eligible.contains(first.tool) else { continue }
            var peak = clamp(first.usedPercent)
            var previous = first
            var segmentStart = first.sampledAt
            for point in sorted.dropFirst() {
                let currentUsed = clamp(point.usedPercent)
                if Self.isMaterialRefill(
                    tool: first.tool, previous: previous.usedPercent, peak: peak, current: currentUsed
                ) {
                    // The boundary is a boundary either way; only the record
                    // of it is skipped when one is already there.
                    if !skippingExisting || !hasNearbyCompletedSample(
                        accountId: first.accountId,
                        bucketId: first.bucketId,
                        completedAt: point.sampledAt,
                        windowSeconds: point.rawWindowSeconds ?? previous.rawWindowSeconds,
                        in: storage.samples
                    ) {
                        storage.samples.append(SubscriptionWindowSample(
                            accountId: first.accountId,
                            tool: first.tool,
                            bucketId: first.bucketId,
                            windowEnd: point.sampledAt,
                            windowStart: segmentStart,
                            // The window the provider reported while this
                            // cycle was live. Cursor's weekly bucket has
                            // reported 13-, 156- and 168-hour windows, and
                            // ResetsPage sorts a cycle into the sub-daily lane
                            // or the month calendar by this value; `nil` here
                            // would file a recovered 13-hour cycle as a day.
                            rawWindowSeconds: previous.rawWindowSeconds ?? point.rawWindowSeconds,
                            peakUsedPercent: peak,
                            lastUsedPercent: clamp(previous.usedPercent),
                            observationCount: 1,
                            firstSeenAt: segmentStart,
                            lastSeenAt: previous.sampledAt,
                            completedAt: point.sampledAt,
                            completionReason: .legacyTimelineMigration
                        ))
                    }
                    segmentStart = point.sampledAt
                    peak = currentUsed
                } else {
                    peak = max(peak, currentUsed)
                }
                previous = point
            }
        }
    }

    /// Replays retained point observations once with the current reset-signal
    /// model. This repairs low-utilization and reset-time-only transitions
    /// missed by older builds without manufacturing cycles from ordinary
    /// reset forecast drift.
    /// Fill in `resetKind` and `intervalSeconds` for cycles that completed
    /// before those existed, from the observations that were recorded at the
    /// time. The inputs are the same two the live path uses: the reset the
    /// cycle was still carrying just before it refilled, and the reset the
    /// next observation reported.
    private func classifyStoredResets(
        _ points: [FillTimelinePoint],
        in storage: inout Storage
    ) {
        let grouped = Dictionary(grouping: points) {
            SubscriptionHistoryKey(accountId: $0.accountId, bucketId: $0.bucketId)
        }
        var sortedByKey: [SubscriptionHistoryKey: [FillTimelinePoint]] = [:]
        for (key, raw) in grouped {
            sortedByKey[key] = raw.sorted { $0.sampledAt < $1.sampledAt }
        }

        // Previous refill per bucket, for the gap between them.
        var previousEnd: [SubscriptionHistoryKey: Date] = [:]
        let order = storage.samples.indices.sorted {
            storage.samples[$0].windowEnd < storage.samples[$1].windowEnd
        }
        for index in order {
            let sample = storage.samples[index]
            guard sample.isCompleted, !RetiredQuotaProviders.contains(sample.tool) else { continue }
            let key = SubscriptionHistoryKey(
                accountId: sample.accountId, bucketId: sample.bucketId
            )
            defer { previousEnd[key] = sample.windowEnd }

            if storage.samples[index].intervalSeconds == nil, let last = previousEnd[key] {
                storage.samples[index].intervalSeconds =
                    sample.windowEnd.timeIntervalSince(last)
            }
            guard sample.resetKind == nil else { continue }
            guard let completedAt = sample.completedAt,
                  let sorted = sortedByKey[key],
                  // The observation that saw the refill…
                  let refillIndex = Self.indexOfRefillObservation(
                      in: sorted,
                      completedAt: completedAt,
                      rawWindowSeconds: sample.rawWindowSeconds
                  ),
                  let newReset = sorted[refillIndex].resetAt,
                  // …and the last one before it that reported a reset, which
                  // is not always the row immediately above. Not every point
                  // carries one, and the migration passes can place a cycle on
                  // a point that does not, so neither the match nor its
                  // predecessor can assume it.
                  let reportedReset = sorted[..<refillIndex]
                      .reversed()
                      .lazy
                      .compactMap(\.resetAt)
                      .first
            else {
                // Recorded as asked-and-unanswerable, so the pass does not come
                // back to it on every launch for evidence that is gone.
                storage.samples[index].resetKind = .unobserved
                continue
            }

            storage.samples[index].resetKind = Self.classifyReset(
                reportedResetAt: reportedReset,
                newResetAt: newReset,
                observedAt: completedAt,
                rawWindowSeconds: sample.rawWindowSeconds
                    ?? sorted[refillIndex - 1].rawWindowSeconds
            ) ?? .unobserved
        }
    }

    private func repairMissedResetSignals(
        _ points: [FillTimelinePoint],
        in storage: inout Storage,
        limitedTo tools: Set<ToolType>? = nil
    ) {
        let eligible = tools ?? Self.supportedTools
        let grouped = Dictionary(grouping: points) {
            SubscriptionHistoryKey(accountId: $0.accountId, bucketId: $0.bucketId)
        }
        for (_, rawPoints) in grouped {
            let sorted = rawPoints.sorted { $0.sampledAt < $1.sampledAt }
            guard let first = sorted.first,
                  sorted.count > 1,
                  eligible.contains(first.tool)
            else { continue }

            var previous = first
            var segmentStart = first.sampledAt
            var segmentPeak = clamp(first.usedPercent)
            var segmentObservationCount = 1
            var addedRepair = false

            for point in sorted.dropFirst() {
                let currentUsed = clamp(point.usedPercent)
                let windowSeconds = previous.rawWindowSeconds ?? point.rawWindowSeconds
                let previousResetAt = previous.resetAt ?? previous.sampledAt
                let provisional = SubscriptionWindowSample(
                    accountId: first.accountId,
                    tool: first.tool,
                    bucketId: first.bucketId,
                    windowEnd: previousResetAt,
                    windowStart: segmentStart,
                    rawWindowSeconds: windowSeconds,
                    peakUsedPercent: segmentPeak,
                    lastUsedPercent: clamp(previous.usedPercent),
                    observationCount: segmentObservationCount,
                    firstSeenAt: segmentStart,
                    lastSeenAt: previous.sampledAt
                )
                let newResetAt = point.resetAt ?? previousResetAt
                let reason = completionReason(
                    for: provisional,
                    newUsedPercent: currentUsed,
                    newResetAt: newResetAt,
                    now: point.sampledAt
                )

                if let reason {
                    if !hasNearbyCompletedSample(
                        accountId: first.accountId,
                        bucketId: first.bucketId,
                        completedAt: point.sampledAt,
                        windowSeconds: windowSeconds,
                        in: storage.samples
                    ) {
                        storage.samples.append(SubscriptionWindowSample(
                            accountId: first.accountId,
                            tool: first.tool,
                            bucketId: first.bucketId,
                            windowEnd: point.sampledAt,
                            windowStart: segmentStart,
                            rawWindowSeconds: windowSeconds,
                            peakUsedPercent: segmentPeak,
                            lastUsedPercent: clamp(previous.usedPercent),
                            observationCount: segmentObservationCount,
                            firstSeenAt: segmentStart,
                            lastSeenAt: previous.sampledAt,
                            completedAt: point.sampledAt,
                            completionReason: reason
                        ))
                        addedRepair = true
                    }
                    segmentStart = point.sampledAt
                    segmentPeak = currentUsed
                    segmentObservationCount = 1
                } else {
                    segmentPeak = max(segmentPeak, currentUsed)
                    segmentObservationCount += 1
                }
                previous = point
            }

            guard addedRepair else { continue }
            let activeIndex = storage.samples.indices
                .filter {
                    storage.samples[$0].accountId == first.accountId
                        && storage.samples[$0].bucketId == first.bucketId
                        && !storage.samples[$0].isCompleted
                }
                .max { storage.samples[$0].lastSeenAt < storage.samples[$1].lastSeenAt }
            guard let activeIndex,
                  storage.samples[activeIndex].firstSeenAt < segmentStart
            else { continue }

            let currentResetAt = previous.resetAt ?? storage.samples[activeIndex].windowEnd
            let currentWindowSeconds = previous.rawWindowSeconds
                ?? storage.samples[activeIndex].rawWindowSeconds
            storage.samples[activeIndex] = SubscriptionWindowSample(
                accountId: first.accountId,
                tool: first.tool,
                bucketId: first.bucketId,
                windowEnd: currentResetAt,
                windowStart: currentWindowSeconds.map {
                    currentResetAt.addingTimeInterval(-TimeInterval($0))
                } ?? segmentStart,
                rawWindowSeconds: currentWindowSeconds,
                peakUsedPercent: segmentPeak,
                lastUsedPercent: clamp(previous.usedPercent),
                observationCount: segmentObservationCount,
                firstSeenAt: segmentStart,
                lastSeenAt: previous.sampledAt
            )
        }
    }

    private func hasNearbyCompletedSample(
        accountId: String,
        bucketId: String,
        completedAt: Date,
        windowSeconds: Int?,
        in samples: [SubscriptionWindowSample]
    ) -> Bool {
        let tolerance = Self.repairDuplicateTolerance(windowSeconds: windowSeconds)
        return samples.contains {
            $0.accountId == accountId
                && $0.bucketId == bucketId
                && $0.completedAt.map { abs($0.timeIntervalSince(completedAt)) <= tolerance } == true
        }
    }

    private static func repairDuplicateTolerance(windowSeconds: Int?) -> TimeInterval {
        switch windowSeconds {
        case let seconds? where seconds <= 6 * 3_600:
            return 10 * 60
        case let seconds? where seconds <= 8 * 86_400:
            return 2 * 3_600
        case let seconds? where seconds <= 45 * 86_400:
            return 12 * 3_600
        default:
            return 2 * 3_600
        }
    }

    public func samples(
        accountId: String,
        bucketId: String,
        now: Date = Date(),
        includeCurrent: Bool = true,
        limit: Int? = nil
    ) -> [SubscriptionWindowSample] {
        let (storage, index) = loadIndexed()
        let key = SubscriptionHistoryKey(accountId: accountId, bucketId: bucketId)
        guard let positions = index[key] else { return [] }
        // Positions are ascending, so `sort` is handed the same sequence the
        // whole-array filter used to produce and returns the same order.
        var matching = positions.compactMap { position -> SubscriptionWindowSample? in
            let sample = storage.samples[position]
            guard includeCurrent || sample.isCompleted else { return nil }
            return sample
        }
        matching.sort { sampleSortDate($0) > sampleSortDate($1) }
        if let limit, matching.count > limit {
            matching = Array(matching.prefix(limit))
        }
        return matching
    }

    public func allSamples() -> [SubscriptionWindowSample] { load().samples }
    public func allRedemptions() -> [QuotaResetRedemption] { load().redemptions ?? [] }
    public func allResetCreditGrants() -> [QuotaResetRedemption] { load().resetCreditGrants ?? [] }
    public func allFeatureResets() -> [SubscriptionWindowSample] { load().featureResets ?? [] }

    private func observeFeatures(_ quota: AccountQuota, now: Date, storage: inout Storage) -> Bool {
        var changed = false
        for bucket in quota.buckets where !bucket.supportsForecast {
            guard let remaining = bucket.quantity?.remaining else { continue }
            let key = PrivacyPreservingHash.fileComponent(prefix: "feature", rawValue: quota.accountId + ":" + bucket.id)
            let sample = ChatGPTChatAllowanceSample(id: bucket.id, remaining: remaining, resetAt: bucket.resetAt, observedAt: now)
            let previous = storage.featureObservations?[key]
            // Same reason as the cycle loop: a message ageing out returns a
            // unit without anything having reset, and an untouched
            // allowance's reset moves with the clock. A rolling read is
            // never an observation to compare against — it only ends the
            // one a spent allowance left, recording the refill if it rose.
            if bucket.hasRollingReset && previous == nil { continue }
            guard previous == nil || now > previous!.sample.observedAt else { continue }
            if storage.featureObservations == nil { storage.featureObservations = [:] }
            storage.featureObservations?[key] = bucket.hasRollingReset ? nil
                : FeatureObservation(sample: sample, plan: quota.plan, identity: quota.chatGPTChat?.accountIdentity)
            changed = true
            guard let previous, previous.plan == quota.plan, previous.identity == quota.chatGPTChat?.accountIdentity else { continue }
            let old = previous.sample
            let crossed = old.resetAt.map { $0 <= now } ?? false
            let advanced = old.resetAt.flatMap { oldDate in bucket.resetAt.map { $0.timeIntervalSince(oldDate) >= Self.deadlineTolerance } } ?? false
            // A remaining count alone has no comparable utilization
            // threshold for inferring an early reset.
            guard crossed, advanced, !bucket.hasRollingReset else { continue }
            let details = QuotaResetDetails(previousResetAt: old.resetAt, nextResetAt: bucket.resetAt,
                previousUsedPercent: 0, nextUsedPercent: 0, observedAfter: old.observedAt, observedBefore: now,
                plan: quota.plan, previousRemaining: old.remaining, nextRemaining: remaining)
            let record = SubscriptionWindowSample(accountId: quota.accountId, tool: quota.tool, bucketId: bucket.id,
                windowEnd: now, peakUsedPercent: 0, lastUsedPercent: 0, observationCount: 2,
                firstSeenAt: old.observedAt, lastSeenAt: old.observedAt, completedAt: now,
                completionReason: .scheduledReset, resetKind: .onSchedule, resetDetails: details)
            if storage.featureResets == nil { storage.featureResets = [] }
            storage.featureResets?.append(record)
        }
        return changed
    }

    // MARK: - Reset credits

    /// Record inventory evidence before inspecting the bucket transition.
    private func recordResetCredits(
        _ quota: AccountQuota,
        now: Date,
        storage: inout Storage,
        index: [SubscriptionHistoryKey: [Int]]
    ) -> Bool {
        let credits = quota.resetCredits
        var changed = false
        var incoming = credits?.redemptions ?? []

        if let tokens = credits?.tokens {
            let previous = storage.resetCreditInventories?[quota.accountId]
            if previous == nil || now > previous!.observedAt {
                if let previous {
                    var inferred = ResetCredits.inferredRedemptions(
                        previous: previous.tokens, previousObservedAt: previous.observedAt,
                        current: tokens, now: now)
                    if credits?.inferenceRequiresObservedReset == true {
                        inferred = inferred.filter { event in
                            quota.buckets.contains { bucket in
                                guard event.clears?.contains(bucket.id) ?? true else { return false }
                                let key = SubscriptionHistoryKey(accountId: quota.accountId, bucketId: bucket.id)
                                guard let position = index[key]?.last(where: { !storage.samples[$0].isCompleted }) else { return false }
                                let old = storage.samples[position]
                                if let pending = storage.pendingResets?[key],
                                   !Self.matchesOldState(pending.details, used: bucket.usedPercent, deadline: bucket.resetAt),
                                   Self.matchesNewState(pending, used: bucket.usedPercent, deadline: bucket.resetAt, now: now),
                                   Self.isLateCredit(event, bucketId: bucket.id, boundary: pending.next.firstSeenAt, now: now) {
                                    return true
                                }
                                if let priorPosition = index[key]?.last(where: { storage.samples[$0].isCompleted }),
                                   let boundary = storage.samples[priorPosition].completedAt,
                                   storage.samples[priorPosition].resetConfirmedAt != nil,
                                   Self.deadlinesMatch(bucket.resetAt, old.windowEnd),
                                   Self.isLateCredit(event, bucketId: bucket.id, boundary: boundary, now: now) {
                                    return true
                                }
                                return now > old.lastSeenAt && now < old.windowEnd && bucket.usedPercent < old.lastUsedPercent
                            }
                        }
                    }
                    incoming += inferred
                }
                if storage.resetCreditInventories == nil { storage.resetCreditInventories = [:] }
                storage.resetCreditInventories?[quota.accountId] = ResetCreditInventory(observedAt: now, tokens: tokens)
                changed = true
            }
        }

        if !incoming.isEmpty {
            let (merged, _) = Self.merge(incoming, into: storage.redemptions ?? [], quota: quota)
            if merged != (storage.redemptions ?? []) { storage.redemptions = merged; changed = true }
        }
        if let grants = credits?.grants, !grants.isEmpty {
            let (merged, _) = Self.merge(grants, into: storage.resetCreditGrants ?? [], quota: quota)
            if merged != (storage.resetCreditGrants ?? []) { storage.resetCreditGrants = merged; changed = true }
        }

        return changed
    }

    private static func unusedCredits(_ receipts: [ResetCreditEvent], samples: [SubscriptionWindowSample],
                                      positions: [Int]) -> [ResetCreditEvent] {
        let spentIDs = Set(positions.compactMap { samples[$0].creditResetID })
        let legacyDates = Set(positions.compactMap { position in
            samples[position].creditResetID == nil ? samples[position].creditRedemptionDate : nil
        })
        return receipts.filter { !spentIDs.contains($0.id) && !legacyDates.contains($0.occurredAt) }
    }

    private static func availableCredit(_ receipts: [ResetCreditEvent], samples: [SubscriptionWindowSample],
                                        positions: [Int], current: SubscriptionWindowSample, now: Date) -> ResetCreditEvent? {
        availableCredit(unusedCredits(receipts, samples: samples, positions: positions), current: current, now: now)
    }

    private static func availableCredit(_ unused: [ResetCreditEvent], current: SubscriptionWindowSample,
                                        now: Date) -> ResetCreditEvent? {
        let gap = now.timeIntervalSince(current.lastSeenAt)
        guard gap <= wideCreditMatchWindow else { return nil }
        let candidates = unused.filter {
            $0.occurredAt >= current.lastSeenAt && $0.occurredAt <= now && $0.occurredAt < current.windowEnd
                && ($0.clears?.contains(current.bucketId) ?? true)
        }
        return gap <= closeCreditMatchWindow || candidates.count == 1 ? candidates.last : nil
    }

    private static func lateCredit(_ receipts: [ResetCreditEvent], samples: [SubscriptionWindowSample],
                                   positions: [Int], bucketId: String, boundary: Date, now: Date) -> ResetCreditEvent? {
        let candidates = unusedCredits(receipts, samples: samples, positions: positions).filter {
            isLateCredit($0, bucketId: bucketId, boundary: boundary, now: now)
        }
        return candidates.count == 1 ? candidates.first : nil
    }

    private static func isLateCredit(_ event: ResetCreditEvent, bucketId: String, boundary: Date, now: Date) -> Bool {
        guard event.isInferred, let observedAfter = event.observedAfter else { return false }
        return observedAfter <= boundary && boundary.timeIntervalSince(observedAfter) <= closeCreditMatchWindow
            && event.occurredAt > boundary && event.occurredAt <= now
            && event.occurredAt.timeIntervalSince(boundary) <= closeCreditMatchWindow
            && (event.clears?.contains(bucketId) ?? true)
    }

    private func attachResetCredits(_ receipts: [ResetCreditEvent], accountId: String,
                                    storage: inout Storage, index: [SubscriptionHistoryKey: [Int]]) -> Bool {
        guard !receipts.isEmpty else { return false }
        var changed = false
        for (key, positions) in index where key.accountId == accountId {
            var available = Self.unusedCredits(receipts, samples: storage.samples, positions: positions)
            for position in positions.reversed() {
                let sample = storage.samples[position]
                guard sample.completionReason != .scheduledReset,
                      sample.resetKind != .onSchedule,
                      sample.resetDetails.map({ $0.nextUsedPercent < $0.previousUsedPercent }) ?? true,
                      let event = Self.creditMatch(for: sample, events: available) else { continue }
                Self.markCreditReset(event, on: &storage.samples[position])
                available.removeAll { $0.id == event.id }
                changed = true
            }
        }
        return changed
    }

    private static func merge(
        _ events: [ResetCreditEvent], into saved: [QuotaResetRedemption], quota: AccountQuota
    ) -> ([QuotaResetRedemption], added: Bool) {
        var byID = Dictionary(saved.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        var added = false
        for event in events {
            let record = QuotaResetRedemption(accountId: quota.accountId, tool: quota.tool, credit: event)
            if byID[record.id] == nil { added = true }
            if byID[record.id]?.credit.isInferred != true || !event.isInferred {
                byID[record.id] = record
            }
        }
        return (byID.values.sorted { $0.credit.occurredAt < $1.credit.occurredAt }, added)
    }

    /// Observation gaps up to this long tie a credit to a refill outright.
    static let closeCreditMatchWindow: TimeInterval = 900
    /// Longer gaps — the hourly fill timeline older cycles were rebuilt
    /// from — tie one only to an early refill with exactly one credit spent
    /// inside it. Past this, a long offline interval cannot say which reset
    /// the credit paid for; the receipt is kept and the source left open.
    static let wideCreditMatchWindow: TimeInterval = 3 * 3_600

    /// The credit spent on a closed cycle's refill, if one was spent inside
    /// the interval the refill was observed in: `resetDetails`' when the
    /// cycle has it, otherwise `(lastSeenAt, completedAt]` — `lastSeenAt`
    /// stays on the last pre-refill read when a cycle closes.
    static func creditMatch(for sample: SubscriptionWindowSample, events: [ResetCreditEvent]) -> ResetCreditEvent? {
        guard let completed = sample.completedAt, sample.creditRedemptionDate == nil else { return nil }
        let after = sample.resetDetails?.observedAfter ?? sample.lastSeenAt
        let before = sample.resetDetails?.observedBefore ?? completed
        guard before >= after else { return nil }
        let candidates = events.filter { event in
            event.occurredAt >= after && event.occurredAt <= before
                && (event.clears?.contains(sample.bucketId) ?? true)
        }
        if candidates.isEmpty, sample.resetConfirmedAt != nil {
            let late = events.filter {
                isLateCredit($0, bucketId: sample.bucketId, boundary: completed,
                             now: completed.addingTimeInterval(closeCreditMatchWindow))
            }
            return late.count == 1 ? late.first : nil
        }
        guard !candidates.isEmpty else { return nil }
        let gap = before.timeIntervalSince(after)
        if gap <= closeCreditMatchWindow {
            return candidates.max { $0.occurredAt < $1.occurredAt }
        }
        guard gap <= wideCreditMatchWindow, sample.refilledEarly, candidates.count == 1 else { return nil }
        return candidates[0]
    }

    static func markCreditReset(_ event: ResetCreditEvent, on sample: inout SubscriptionWindowSample) {
        sample.creditResetID = event.id
        sample.creditResetAt = event.occurredAt
        sample.creditResetInferred = event.isInferred ? true : nil
        if !event.isInferred, var details = sample.resetDetails {
            details.creditRedeemedAt = event.occurredAt
            sample.resetDetails = details
        }
    }

    public func prune(retentionDays: Int, now: Date = Date()) {
        var storage = load()
        pruneInPlace(&storage, retentionDays: retentionDays, now: now)
        save(storage)
    }

    public func eraseAll() {
        cachedStorage = Storage()
        cachedIndex = [:]
        pendingStorage = nil
        pendingFlushTask?.cancel()
        pendingFlushTask = nil
        lastSavedAt = nil
        isFileUnreadable = false
        stateFile.removeAll()
    }

    public func flushPendingWrites() async {
        if let storage = pendingStorage {
            persist(storage)
            pendingStorage = nil
            lastSavedAt = Date()
        }
        pendingFlushTask?.cancel()
        pendingFlushTask = nil
    }

    private static func deadlinesMatch(_ lhs: Date?, _ rhs: Date?) -> Bool {
        guard let lhs, let rhs else { return lhs == rhs }
        return abs(lhs.timeIntervalSince(rhs)) <= deadlineTolerance
    }

    private static func isFullWindow(_ deadline: Date?, at timestamp: Date, seconds: Int?) -> Bool {
        guard let seconds, seconds > 0 else { return false }
        return deadlinesMatch(deadline, timestamp.addingTimeInterval(Double(seconds)))
    }

    private static func matchesOldState(_ details: QuotaResetDetails, used: Double, deadline: Date?) -> Bool {
        guard deadlinesMatch(details.previousResetAt, deadline) else { return false }
        let distance = abs(details.previousUsedPercent - used)
        if deadlinesMatch(details.previousResetAt, details.nextResetAt),
           distance >= abs(details.nextUsedPercent - used) { return false }
        return distance <= oldUsageTolerance(details.previousUsedPercent)
    }

    private static func oldUsageTolerance(_ previous: Double) -> Double {
        max(0.5, min(5, previous * 0.1))
    }

    private static func matchesNewState(_ pending: PendingReset, used: Double, deadline: Date?, now: Date) -> Bool {
        guard now < pending.next.windowEnd else { return false }
        let details = pending.details
        if details.nextResetAt == nil {
            return (deadline == nil && used <= idle)
                || (deadline.map { $0 > pending.next.windowEnd } == true
                    && isFullWindow(deadline, at: now, seconds: pending.next.rawWindowSeconds))
        }
        if deadlinesMatch(details.previousResetAt, details.nextResetAt) {
            // Same-clock evidence has no independent anchor. Require a
            // sustained deficit during confirmation. After confirmation,
            // usage recovery alone cannot distinguish consumption from cache.
            let tolerance = min(oldUsageTolerance(details.previousUsedPercent),
                                (details.previousUsedPercent - details.nextUsedPercent) / 2)
            return (deadlinesMatch(deadline, pending.next.windowEnd) || deadline == nil)
                && details.previousUsedPercent - used >= tolerance
        }
        if deadlinesMatch(deadline, pending.next.windowEnd) { return true }
        // An unused clock can slide on every refresh, then pin at first use.
        return pending.next.peakUsedPercent <= idle
            && now.timeIntervalSince(pending.next.firstSeenAt) <= rollbackGrace
            && isFullWindow(pending.next.windowEnd, at: pending.next.firstSeenAt, seconds: pending.next.rawWindowSeconds)
            && (isFullWindow(deadline, at: now, seconds: pending.next.rawWindowSeconds) && used <= idle
                || deadline.map { $0 >= pending.next.windowEnd && $0 <= now.addingTimeInterval(Double(pending.next.rawWindowSeconds ?? 0)) } == true)
    }

    private static func anchor(_ sample: inout SubscriptionWindowSample, to deadline: Date, seconds: Int?) {
        sample.windowEnd = deadline
        sample.windowStart = seconds.map { deadline.addingTimeInterval(-Double($0)) }
    }

    private static func accumulate(_ used: Double, now: Date, in sample: inout SubscriptionWindowSample) {
        sample.peakUsedPercent = max(sample.peakUsedPercent, used)
        sample.lastUsedPercent = used
        sample.observationCount += 1
        sample.lastSeenAt = max(sample.lastSeenAt, now)
    }

    private static func mergeObservations(_ fragment: SubscriptionWindowSample, into sample: inout SubscriptionWindowSample) {
        sample.firstSeenAt = min(sample.firstSeenAt, fragment.firstSeenAt)
        if fragment.lastSeenAt > sample.lastSeenAt {
            sample.lastSeenAt = fragment.lastSeenAt
            sample.lastUsedPercent = fragment.lastUsedPercent
        }
        sample.peakUsedPercent = max(sample.peakUsedPercent, fragment.peakUsedPercent)
        sample.observationCount += fragment.observationCount
    }

    private static func resetDetails(_ current: SubscriptionWindowSample, quota: AccountQuota,
                                     used: Double, deadline: Date?, now: Date) -> QuotaResetDetails {
        var details = QuotaResetDetails(previousResetAt: current.windowEnd, nextResetAt: deadline,
                                        previousUsedPercent: current.lastUsedPercent, nextUsedPercent: used,
                                        observedAfter: current.lastSeenAt, observedBefore: now, plan: quota.plan)
        if quota.queriedAt >= current.lastSeenAt, quota.queriedAt < now {
            details.observedReadingAt = quota.queriedAt
        }
        return details
    }

    private static func close(_ sample: inout SubscriptionWindowSample, details: QuotaResetDetails, at boundary: Date,
                              reason: SubscriptionWindowSample.CompletionReason, credit: ResetCreditEvent? = nil,
                              confirmedAt: Date? = nil, samples: [SubscriptionWindowSample], positions: [Int]) {
        if reason == .scheduledReset {
            sample.resetKind = .onSchedule
        } else if deadlinesMatch(sample.windowEnd, details.nextResetAt) {
            sample.resetKind = .earlyClockUnchanged
        } else if let seconds = sample.rawWindowSeconds, seconds > 0,
                  let next = details.nextResetAt,
                  abs(next.timeIntervalSince(boundary) - Double(seconds)) <= Double(seconds) * resetToleranceFraction {
            sample.resetKind = .earlyClockRestarted
        } else {
            sample.resetKind = .earlyUnclear
        }
        sample.resetDetails = details
        sample.completedAt = boundary
        sample.completionReason = reason
        sample.resetConfirmedAt = confirmedAt
        sample.intervalSeconds = previousRefill(in: samples, positions: positions, before: boundary)
            .map { boundary.timeIntervalSince($0) }
        sample.windowEnd = boundary
        if let credit { markCreditReset(credit, on: &sample) }
    }

    // MARK: - Reset inference

    private func completionReason(
        for current: SubscriptionWindowSample,
        newUsedPercent: Double,
        newResetAt: Date,
        now: Date
    ) -> SubscriptionWindowSample.CompletionReason? {
        if Self.isMaterialRefill(
            tool: current.tool,
            previous: current.lastUsedPercent,
            peak: current.peakUsedPercent,
            current: newUsedPercent
        ) {
            return .refillDetected
        }

        let window = TimeInterval(current.rawWindowSeconds ?? 86_400)
        let resetAdvance = max(0, newResetAt.timeIntervalSince(current.windowEnd))
        let meaningfulAdvance = max(300, window * Self.strongResetAdvanceFraction)
        if resetAdvance >= meaningfulAdvance {
            // A provider can refill and consume again between polls, so a
            // clear move into the next reset window is sufficient even when
            // the newly observed usage is equal to or above the old value.
            return .scheduledReset
        }

        let weakAdvance = max(300, window * Self.weakResetAdvanceFraction)
        let crossedOldBoundary = now >= current.windowEnd.addingTimeInterval(-120)
        if crossedOldBoundary && resetAdvance >= weakAdvance {
            return .scheduledReset
        }

        // A qualifying Antigravity drop has already returned above.
        // Jitter must not strengthen a weak advance of the reset clock.
        guard current.tool != .antigravity else { return nil }
        let usageDrop = max(0, current.lastUsedPercent - newUsedPercent)
        let usageThreshold = Self.materialRefillThreshold(previous: current.lastUsedPercent)
        if usageDrop >= Self.minimumWeakUsageDrop,
           resetAdvance >= weakAdvance,
           usageDrop / usageThreshold + resetAdvance / meaningfulAdvance >= 1 {
            // Two concordant weak signals can identify a refill even though
            // neither clears its standalone threshold.
            return .scheduledReset
        }
        return nil
    }

    /// Did the window end when it said it would, and if not, what happened to
    /// the next boundary?
    ///
    /// Deliberately not a table of provider habits. Over ~600 real boundaries
    /// OpenAI's weekly buckets restart the clock in 85% of cycles while
    /// Anthropic's ran on schedule 128 times out of 128, but that was one
    /// 50-day window on one machine: "never seen" is not "never happens", and
    /// a bucket that changes behaviour should be described correctly without a
    /// code change.
    static func classifyReset(
        reportedResetAt: Date,
        newResetAt: Date,
        observedAt: Date,
        rawWindowSeconds: Int?
    ) -> SubscriptionWindowSample.ResetKind? {
        guard let rawWindowSeconds, rawWindowSeconds > 0 else { return nil }
        let window = TimeInterval(rawWindowSeconds)
        let tolerance = window * resetToleranceFraction
        if reportedResetAt.timeIntervalSince(observedAt) <= tolerance {
            return .onSchedule
        }
        // The two bands overlap near the start of a window — an hour into a
        // week, a boundary that has not moved is 167 hours out, which is also
        // within tolerance of a full window from here. Testing in order would
        // always answer "restarted"; the nearer explanation wins instead.
        let restartedBy = abs(
            newResetAt.timeIntervalSince(observedAt.addingTimeInterval(window))
        )
        let unchangedBy = abs(newResetAt.timeIntervalSince(reportedResetAt))
        guard min(restartedBy, unchangedBy) <= tolerance else { return .earlyUnclear }
        return unchangedBy <= restartedBy ? .earlyClockUnchanged : .earlyClockRestarted
    }

    /// Which observation saw the refill that ended a cycle.
    ///
    /// Matched by nearest timestamp rather than by the first at or after
    /// `completedAt`. The two clocks are not the same one: the timeline point
    /// is written by `UsageFillTimelineStore.observe` a moment before this
    /// store is told, and each takes its own `Date()`, so the refill
    /// observation normally sits *just before* `completedAt`. Reaching forward
    /// instead picked the following poll, which made the observation before it
    /// — the refill itself, already carrying the new reset — stand in for the
    /// reset the old cycle had been reporting.
    ///
    /// A match further away than half a window is not the refill; the sample
    /// stays unclassified rather than being classified from the wrong pair.
    static func indexOfRefillObservation(
        in sorted: [FillTimelinePoint],
        completedAt: Date,
        rawWindowSeconds: Int?
    ) -> Int? {
        guard !sorted.isEmpty else { return nil }
        var best: (index: Int, distance: TimeInterval)?
        for (index, point) in sorted.enumerated() {
            let distance = abs(point.sampledAt.timeIntervalSince(completedAt))
            if best == nil || distance < best!.distance {
                best = (index, distance)
            } else if point.sampledAt > completedAt {
                // Sorted ascending, so nothing later can be closer.
                break
            }
        }
        guard let best else { return nil }
        let window = TimeInterval(rawWindowSeconds ?? 86_400)
        return best.distance <= window / 2 ? best.index : nil
    }

    /// When this bucket last refilled, for the gap between refills.
    ///
    /// `positions` are the caller's index entries for one account + bucket,
    /// so the account and bucket have already been matched.
    private static func previousRefill(
        in samples: [SubscriptionWindowSample],
        positions: [Int],
        before: Date
    ) -> Date? {
        positions.lazy
            .map { samples[$0] }
            .filter {
                $0.isCompleted && $0.windowEnd < before
                    && !AntigravityRefillEvidence.isUncorroboratedStoredRefill($0)
            }
            .map(\.windowEnd)
            .max()
    }

    private static func isMaterialRefill(tool: ToolType, previous: Double, peak: Double, current: Double) -> Bool {
        let normalizedPrevious = min(100, max(0, previous))
        let normalizedPeak = min(100, max(0, peak))
        let normalizedCurrent = min(100, max(0, current))
        if tool == .antigravity {
            return AntigravityRefillEvidence.isDecisiveDrop(previous: normalizedPrevious, current: normalizedCurrent)
        }
        let threshold = materialRefillThreshold(previous: normalizedPrevious)
        return normalizedPrevious - normalizedCurrent >= threshold
            && normalizedPeak - normalizedCurrent >= threshold
    }

    private static func materialRefillThreshold(previous: Double) -> Double {
        max(minimumStrongUsageDrop, min(15, previous * 0.2))
    }

    private func makeCurrentSample(
        quota: AccountQuota,
        bucket: QuotaBucket,
        used: Double,
        resetAt: Date,
        now: Date
    ) -> SubscriptionWindowSample {
        SubscriptionWindowSample(
            accountId: quota.accountId,
            tool: quota.tool,
            bucketId: bucket.id,
            windowEnd: resetAt,
            windowStart: bucket.rawWindowSeconds.map {
                resetAt.addingTimeInterval(-TimeInterval($0))
            },
            rawWindowSeconds: bucket.rawWindowSeconds,
            peakUsedPercent: used,
            lastUsedPercent: used,
            observationCount: 1,
            firstSeenAt: now,
            lastSeenAt: now
        )
    }

    // MARK: - Persistence

    private func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return 0 }
        return min(100, max(0, value))
    }

    private func sampleSortDate(_ sample: SubscriptionWindowSample) -> Date {
        sample.completedAt ?? sample.lastSeenAt
    }

    private func load() -> Storage {
        if let cachedStorage { return cachedStorage }
        let result = stateFile.read(Self.decodeStorage)
        isFileUnreadable = stateFile.primaryCouldNotBeRead
        switch result {
        case .missing:
            break
        case .unreadable:
            // Unknown, not empty: starting empty here would save one fresh
            // cycle over every completed one on the next flush.
            isFileUnreadable = true
        case .recovered(let storage):
            cachedStorage = storage
            cachedIndex = nil
            return storage
        case .loaded(let storage):
            cachedStorage = storage
            cachedIndex = nil
            return storage
        }
        let empty = Storage()
        cachedStorage = empty
        cachedIndex = [:]
        return empty
    }

    /// An obsolete schema still starts fresh. A newer schema is unreadable
    /// to this build, so LastGoodStateFile can offer a readable backup.
    private static func decodeStorage(_ data: Data) throws -> Storage {
        let header = try JSONDecoder().decode(VersionHeader.self, from: data)
        guard header.schemaVersion <= storageSchemaVersion else { throw StorageError.newerSchema }
        guard header.schemaVersion == storageSchemaVersion else { return Storage() }
        return try JSONDecoder().decode(Storage.self, from: data)
    }

    /// The cached storage together with the sample positions of each
    /// account + bucket, building the index on first use.
    private func loadIndexed() -> (Storage, [SubscriptionHistoryKey: [Int]]) {
        let storage = load()
        if let cachedIndex { return (storage, cachedIndex) }
        let built = Self.buildIndex(storage.samples)
        cachedIndex = built
        return (storage, built)
    }

    private static func buildIndex(
        _ samples: [SubscriptionWindowSample]
    ) -> [SubscriptionHistoryKey: [Int]] {
        var index: [SubscriptionHistoryKey: [Int]] = [:]
        for position in samples.indices {
            let sample = samples[position]
            let key = SubscriptionHistoryKey(
                accountId: sample.accountId, bucketId: sample.bucketId
            )
            index[key, default: []].append(position)
        }
        return index
    }

    /// `index` is the caller's, kept in step with `storage`; passing `nil`
    /// (the default) drops the cached one and the next reader rebuilds it.
    private func save(_ storage: Storage, index: [SubscriptionHistoryKey: [Int]]? = nil,
                      immediately: Bool = false) {
        cachedStorage = storage
        cachedIndex = index
        let now = Date()
        if !immediately, let last = lastSavedAt, now.timeIntervalSince(last) < Self.saveThrottleInterval {
            pendingStorage = storage
            scheduleFlush(after: Self.saveThrottleInterval - now.timeIntervalSince(last))
            return
        }
        persist(storage)
        pendingStorage = nil
        pendingFlushTask?.cancel()
        pendingFlushTask = nil
        lastSavedAt = now
    }

    private func persist(_ storage: Storage) {
        guard !isFileUnreadable else { return }
        guard let data = try? JSONEncoder().encode(storage) else { return }
        do {
            try stateFile.write(data) { previous in
                do {
                    _ = try Self.decodeStorage(previous)
                    return true
                } catch StorageError.newerSchema {
                    // A readable backup can supply history without replacing
                    // the newer primary on the next observation.
                    throw StorageError.newerSchema
                } catch {
                    return false
                }
            }
        } catch StorageError.newerSchema {
            isFileUnreadable = true
        } catch LastGoodStateFile.WriteError.unreadablePrimary {
            isFileUnreadable = true
        } catch {
            SafeLog.warn("Saving subscription history failed: \(SafeLog.sanitize(error.localizedDescription))")
        }
    }

    private func scheduleFlush(after delay: TimeInterval) {
        guard pendingFlushTask == nil else { return }
        pendingFlushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0.05, delay) * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await self?.flushPendingWrites()
        }
    }

    /// Returns true when samples were dropped, which invalidates every
    /// position an index is holding.
    @discardableResult
    private func pruneInPlace(_ storage: inout Storage, retentionDays: Int, now: Date) -> Bool {
        guard !CostDataSettings.isUnlimitedRetention(retentionDays) else { return false }
        let cutoff = now.addingTimeInterval(-TimeInterval(retentionDays) * 86_400)
        let before = storage.samples.count
        let receiptCount = storage.redemptions?.count ?? 0
        let grantCount = storage.resetCreditGrants?.count ?? 0
        let inventoryCount = storage.resetCreditInventories?.count ?? 0
        let featureCount = storage.featureResets?.count ?? 0
        let observationCount = storage.featureObservations?.count ?? 0
        storage.featureResets?.removeAll { ($0.completedAt ?? $0.lastSeenAt) < cutoff }
        storage.featureObservations = storage.featureObservations?.filter { $0.value.sample.observedAt >= cutoff }
        storage.redemptions?.removeAll { $0.credit.occurredAt < cutoff }
        storage.resetCreditGrants?.removeAll { $0.credit.occurredAt < cutoff }
        storage.resetCreditInventories = storage.resetCreditInventories?.filter { $0.value.observedAt >= cutoff }
        storage.samples.removeAll {
            let relevantDate = $0.completedAt ?? $0.lastSeenAt
            return relevantDate < cutoff
        }
        if storage.pendingResets != nil || storage.rollbackReads != nil || storage.reusableCredits != nil {
            let active = Set(storage.samples.lazy.filter { !$0.isCompleted }.map {
                SubscriptionHistoryKey(accountId: $0.accountId, bucketId: $0.bucketId)
            })
            storage.pendingResets = storage.pendingResets?.filter { active.contains($0.key) }
            storage.rollbackReads = storage.rollbackReads?.filter { active.contains($0.key) }
            storage.reusableCredits = storage.reusableCredits?.filter {
                active.contains($0.key) && $0.value.occurredAt >= cutoff
            }
        }
        return storage.samples.count != before || (storage.redemptions?.count ?? 0) != receiptCount
            || (storage.featureResets?.count ?? 0) != featureCount
            || (storage.featureObservations?.count ?? 0) != observationCount
            || (storage.resetCreditGrants?.count ?? 0) != grantCount
            || (storage.resetCreditInventories?.count ?? 0) != inventoryCount
    }
}
