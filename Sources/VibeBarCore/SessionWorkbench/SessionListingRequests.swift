import Foundation

/// Which sessions the Sessions list has asked the structure sidecar about,
/// and which are still waiting: the bookkeeping behind its background
/// stats lookups (tokens, cost, kind, parent).
///
/// A path is asked about once per size, so a session that grew is asked
/// again. A Claude session active within `ClaudeSubagentUsage.recentWindow`
/// is also asked again once `recentReaskInterval` has passed: its Workflow
/// and background agents write beside the main log while that log stays the
/// same size, and the service judges whether their usage moved on
/// (`SessionStructureService.listings`). A row whose agent usage is only
/// partly folded in, or that its agents moved past, is forgotten once
/// answered (`forget`), so the next pass asks for it again. Nothing about
/// such a row changes in the list's own data while its agents write, so
/// the pass is driven by a timer (`SessionListingRecheck`) that offers
/// `recheckCandidates` to `enqueue`. What has not been answered yet — still queued, or in the batch
/// being read — is forgotten by `cancel()`, so the list asks for it again
/// when it next comes up; a batch taken off the queue and then cut short
/// would otherwise count as asked for the rest of the process and its rows
/// would never get their stats.
public struct SessionListingRequests: Sendable {
    /// The size each path was asked about at.
    private var requested: [String: Int64] = [:]
    /// When each recently active Claude session was last asked about.
    private var askedAt: [String: Date] = [:]
    /// How often a recently active Claude session is asked about again at
    /// the same size.
    static let recentReaskInterval: TimeInterval = 60
    public private(set) var queue: [SessionSummary] = []
    /// The batch being read: off the queue, not answered yet.
    public private(set) var inFlight: [SessionSummary] = []

    public init() {}

    public var hasQueued: Bool { !queue.isEmpty }

    /// Whether `summary` has been asked about at its current size (and,
    /// for a recently active Claude session, recently enough).
    public func isRequested(_ summary: SessionSummary) -> Bool {
        isRequested(summary, now: Date())
    }

    public func isRequested(_ summary: SessionSummary, now: Date) -> Bool {
        guard requested[summary.sourcePath] == summary.sizeBytes else { return false }
        guard Self.isRecentClaude(summary, now: now), let asked = askedAt[summary.sourcePath] else { return true }
        return now.timeIntervalSince(asked) < Self.recentReaskInterval
    }

    static func isRecentClaude(_ summary: SessionSummary, now: Date) -> Bool {
        guard summary.provider == .claude, let active = summary.lastActiveAt else { return false }
        return now.timeIntervalSince(active) < ClaudeSubagentUsage.recentWindow
    }

    /// Queue every session the sidecar can describe that has not been asked
    /// about at its current size. Returns whether anything was queued.
    @discardableResult
    public mutating func enqueue(_ summaries: [SessionSummary], atFront: Bool, now: Date = Date()) -> Bool {
        var fresh: [SessionSummary] = []
        let queued = Set((queue + inFlight).map(\.sourcePath))
        for summary in summaries where SessionStructureService.supports(summary.provider) {
            if isRequested(summary, now: now) { continue }
            let reask = requested[summary.sourcePath] == summary.sizeBytes
            requested[summary.sourcePath] = summary.sizeBytes
            if Self.isRecentClaude(summary, now: now) { askedAt[summary.sourcePath] = now }
            // A timed re-ask of a row still waiting: it is already on its way.
            if reask, queued.contains(summary.sourcePath) { continue }
            fresh.append(summary)
        }
        guard !fresh.isEmpty else { return false }
        if atFront { queue.insert(contentsOf: fresh, at: 0) } else { queue.append(contentsOf: fresh) }
        return true
    }

    /// The next batch, moved from the queue to in flight.
    public mutating func takeBatch(limit: Int) -> [SessionSummary] {
        let batch = Array(queue.prefix(max(1, limit)))
        queue.removeFirst(batch.count)
        inFlight = batch
        return batch
    }

    /// Hand part of the batch back to the end of the queue: a fresher page
    /// asked for its rows first.
    public mutating func requeue(_ summaries: [SessionSummary]) {
        let paths = Set(summaries.map(\.sourcePath))
        inFlight.removeAll { paths.contains($0.sourcePath) }
        queue.append(contentsOf: summaries)
    }

    /// The batch in flight was answered.
    public mutating func finishBatch() {
        inFlight.removeAll()
    }

    /// The rows the list's timer offers `enqueue` again although nothing
    /// about them changed in the list: recently active Claude sessions
    /// (`isRecentClaude` — their agents may have written; `enqueue` lets
    /// one through once per `recentReaskInterval`), and rows whose last
    /// answer was a lower bound (`SessionStructureListing.isIncomplete`).
    /// A filter over what the list already holds: no file is read.
    public static func recheckCandidates(
        _ summaries: [SessionSummary],
        listings: [String: SessionStructureListing],
        now: Date = Date()
    ) -> [SessionSummary] {
        summaries.filter { summary in
            guard SessionStructureService.supports(summary.provider) else { return false }
            return isRecentClaude(summary, now: now) || listings[summary.sourcePath]?.isIncomplete == true
        }
    }

    /// Ask about these again next time: they were answered with a partial
    /// result, or one the agents moved past
    /// (`SessionStructureListing.wantsRefresh`).
    public mutating func forget(_ paths: [String]) {
        for path in paths {
            requested.removeValue(forKey: path)
            askedAt.removeValue(forKey: path)
        }
    }

    /// Stop: everything not answered — queued or in flight — is asked for
    /// again next time.
    public mutating func cancel() {
        forget((queue + inFlight).map(\.sourcePath))
        queue.removeAll()
        inFlight.removeAll()
    }
}

/// The Sessions list's periodic re-ask (`SessionListingRequests`): while
/// the page is shown, every `interval` it offers the rows
/// `candidates` names to `enqueue` — the existing request queue, which
/// decides what is actually asked. A tick with no candidates does nothing
/// else; the tick itself reads no file and redraws nothing (the service
/// does the reading off the main actor, and only rows whose answer changed
/// are updated). `stop()` cancels it; `start` again resumes it.
@MainActor
public final class SessionListingRecheck {
    /// The cadence: the same as `SessionListingRequests.recentReaskInterval`,
    /// the most often a recent Claude row is let through again.
    public nonisolated static let defaultInterval: Duration = .seconds(SessionListingRequests.recentReaskInterval)

    private var task: Task<Void, Never>?

    public init() {}

    public var isRunning: Bool { task != nil }

    /// Start ticking (a no-op while already running).
    public func start(
        every interval: Duration = SessionListingRecheck.defaultInterval,
        candidates: @escaping @MainActor () -> [SessionSummary],
        enqueue: @escaping @MainActor ([SessionSummary]) -> Void
    ) {
        guard task == nil else { return }
        task = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { return }
                let due = candidates()
                guard !due.isEmpty else { continue }
                enqueue(due)
            }
        }
    }

    public func stop() {
        task?.cancel()
        task = nil
    }
}
