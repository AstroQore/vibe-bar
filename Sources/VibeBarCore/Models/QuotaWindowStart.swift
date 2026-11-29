import Foundation

/// When a rolling window has not started yet.
///
/// Claude's and Codex's 5-hour and weekly windows begin counting at the
/// account's first request, not on a fixed clock. After a window resets and
/// before the next request, neither provider has a running window to report,
/// and each says so differently:
///
/// - **Codex** (`/wham/usage`, `rate_limit.primary_window` /
///   `secondary_window`): the window is still listed, at `used_percent: 0`,
///   with `reset_after_seconds` equal to `limit_window_seconds` and `reset_at`
///   a whole window after the read — the backend quotes "if you started now".
///   That reset slides forward with every read, so drawing it would be a
///   countdown that never counts down.
/// - **Claude** (`/api/oauth/usage` and the web usage endpoint): the window's
///   entry has no reset time and zero utilization, or the key is left out
///   altogether (`"five_hour": null`).
///
/// Only those headline windows are judged. Per-model, per-feature and every
/// other provider's buckets never carry the flag: nothing on record says they
/// start on first use, and a guess would hide a real countdown.
public enum QuotaWindowStart {
    /// Bucket ids whose windows begin on the account's first request.
    public static let firstUseBucketIDs: Set<String> = ["five_hour", "weekly"]

    /// Tools whose headline windows start on first use.
    public static let firstUseTools: Set<ToolType> = [.codex, .claude]

    /// How far a reported `reset_after_seconds` may fall short of the whole
    /// window and still be "not started". The server computes both numbers
    /// in the same response, so they match to the second; a minute absorbs
    /// rounding without mistaking a window that has run for a minute.
    public static let relativeSlackSeconds: TimeInterval = 60

    /// The same tolerance for an absolute `reset_at`, which is compared with
    /// this Mac's clock and so has to absorb clock skew and request latency.
    public static let absoluteSlackSeconds: TimeInterval = 300

    /// Whether a Codex window, as the usage payload describes it, has not
    /// started. Zero use and a reset a whole window away (or no reset at all);
    /// any use at all means it is running.
    public static func codexWindowIsNotStarted(
        usedPercent: Double,
        windowSeconds: Int?,
        resetAfterSeconds: Double?,
        resetAt: Date?,
        now: Date
    ) -> Bool {
        guard usedPercent == 0, let windowSeconds, windowSeconds > 0 else { return false }
        let window = TimeInterval(windowSeconds)
        if let resetAfterSeconds {
            return resetAfterSeconds >= window - relativeSlackSeconds
        }
        guard let resetAt else { return true }
        return resetAt.timeIntervalSince(now) >= window - absoluteSlackSeconds
    }

    /// Whether a Claude window entry is one that has not started: no reset
    /// time and nothing used. A running window always reports its reset.
    public static func claudeWindowIsNotStarted(utilization: Double, resetAt: Date?) -> Bool {
        utilization == 0 && resetAt == nil
    }

    /// Claude leaves a not-started window out of the payload. A headline
    /// window this account was seen with, whose last reset has since passed
    /// (or which was already not started), and which a whole reading now
    /// leaves out, is that window not started — so it stays on the card with
    /// no countdown rather than vanishing. A window never seen is never made
    /// up: an account whose plan has no 5-hour window keeps not having one.
    public static func carryingUnstartedWindows(
        current: [QuotaBucket],
        previous: [QuotaBucket]?,
        now: Date
    ) -> [QuotaBucket] {
        guard !current.isEmpty, let previous else { return current }
        var result = current
        for id in ["five_hour", "weekly"] where !result.contains(where: { $0.id == id }) {
            guard let seen = previous.first(where: { $0.id == id }) else { continue }
            let ended = seen.notStarted || (seen.resetAt.map { $0 <= now } ?? false)
            guard ended else { continue }
            let unstarted = QuotaBucket(
                id: seen.id,
                title: seen.title,
                shortLabel: seen.shortLabel,
                usedPercent: 0,
                resetAt: nil,
                rawWindowSeconds: seen.rawWindowSeconds,
                groupTitle: seen.groupTitle,
                notStarted: true
            )
            // Headline order: the 5-hour window first, the week after it.
            let index = id == "five_hour"
                ? 0
                : (result.firstIndex(where: { $0.id == "five_hour" }).map { $0 + 1 } ?? 0)
            result.insert(unstarted, at: index)
        }
        return result
    }

    /// What a quota row draws where the reset countdown goes.
    public enum Caption: Equatable, Sendable {
        /// "Not started · starts on first use" — no countdown.
        case notStarted
        /// The ordinary countdown (or "reset passed at …").
        case reset(ResetCountdownFormatter.ResetStatus)
        /// Nothing: no reset is known.
        case none
    }

    /// The caption for a bucket's reset position. A not-started window never
    /// shows a countdown, whatever reset the provider quoted for it.
    public static func caption(for bucket: QuotaBucket, now: Date) -> Caption {
        if bucket.notStarted { return .notStarted }
        guard let status = ResetCountdownFormatter.resetStatus(resetAt: bucket.countdownResetAt, now: now) else {
            return .none
        }
        return .reset(status)
    }
}
