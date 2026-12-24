import Foundation

/// Serializes and coalesces quota-cache writes off the main actor.
///
/// `QuotaCacheStore.save` pretty-prints a whole account's quota, writes it
/// atomically and then sets file permissions — tens of milliseconds of
/// synchronous filesystem work. `QuotaService` used to pay that on the main
/// actor once per successful account refresh, so the refresh a popover-open
/// triggers stalled rendering once per provider.
///
/// Coalescing follows `UsageFillTimelineStore`: the newest quota for an account
/// always wins, and at most one write per account lands per throttle window.
/// Dropping the last few seconds of writes on a hard kill is acceptable here —
/// the file is a warm-start cache whose only job is to show the last known
/// numbers before the first live refresh of the next launch completes.
public actor QuotaCacheWriter {
    public static let shared = QuotaCacheWriter()

    private let throttleInterval: TimeInterval
    private let write: @Sendable (AccountQuota) throws -> Void
    private let remove: @Sendable (String) throws -> Void
    private let sweepLeftovers: @Sendable () -> Void
    /// The leftover sweep runs once per process, before the first write —
    /// one directory listing, here on the writer's executor rather than at
    /// launch on the main actor.
    private var hasSweptLeftovers = false

    private var lastWrittenAt: [String: Date] = [:]
    private var pending: [String: AccountQuota] = [:]
    private var flushTask: Task<Void, Never>?

    public init(
        throttleInterval: TimeInterval = 15,
        write: @escaping @Sendable (AccountQuota) throws -> Void = { try QuotaCacheStore.save($0) },
        remove: @escaping @Sendable (String) throws -> Void = { try QuotaCacheStore.delete(accountId: $0) },
        sweepLeftovers: @escaping @Sendable () -> Void = { QuotaCacheStore.sweepAtomicWriteLeftovers() }
    ) {
        self.throttleInterval = throttleInterval
        self.write = write
        self.remove = remove
        self.sweepLeftovers = sweepLeftovers
    }

    public func save(_ quota: AccountQuota, now: Date = Date()) {
        if let last = lastWrittenAt[quota.accountId],
           now.timeIntervalSince(last) < throttleInterval {
            pending[quota.accountId] = quota
            scheduleFlush(after: throttleInterval - now.timeIntervalSince(last))
            return
        }
        _ = persist(quota, now: now)
    }

    /// A sample recorded while subject persistence is disabled must still
    /// invalidate any older binding if the app exits before the next refresh.
    func saveImmediately(_ quota: AccountQuota) -> Bool {
        persist(quota, now: Date())
    }

    /// Forget an account and delete its file. Routed through the writer rather
    /// than called directly so a throttled write still in flight cannot
    /// resurrect the cache of an account the user just signed out of.
    public func delete(accountId: String) {
        pending.removeValue(forKey: accountId)
        lastWrittenAt.removeValue(forKey: accountId)
        do {
            try remove(accountId)
        } catch {
            SafeLog.warn("Deleting quota cache failed: \(SafeLog.sanitize(error.localizedDescription))")
        }
    }

    public func flushPendingWrites() {
        let queued = pending
        pending = [:]
        flushTask?.cancel()
        flushTask = nil
        let now = Date()
        for quota in queued.values {
            _ = persist(quota, now: now)
        }
    }

    // MARK: - Private

    private func persist(_ quota: AccountQuota, now: Date) -> Bool {
        if !hasSweptLeftovers {
            hasSweptLeftovers = true
            sweepLeftovers()
        }
        lastWrittenAt[quota.accountId] = now
        pending.removeValue(forKey: quota.accountId)
        do {
            try write(quota)
            return true
        } catch {
            SafeLog.warn("Saving quota cache failed: \(SafeLog.sanitize(error.localizedDescription))")
            return false
        }
    }

    private func scheduleFlush(after delay: TimeInterval) {
        if flushTask != nil { return }
        let nanoseconds = UInt64(max(0.05, delay) * 1_000_000_000)
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: nanoseconds)
            await self?.flushPendingWrites()
        }
    }
}
