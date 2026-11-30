import Foundation

/// One downloaded and extracted repository archive.
public struct SkillRepoDownload: Sendable {
    public let root: URL
    public let resolvedBranch: String
    /// The commit the archive was cut from, when the archive says so.
    public let commit: String?

    public init(root: URL, resolvedBranch: String, commit: String?) {
        self.root = root
        self.resolvedBranch = resolvedBranch
        self.commit = commit
    }
}

/// What the commits API said about a branch.
public enum SkillUpstreamHead: Sendable, Hashable {
    case commit(sha: String, etag: String?)
    /// The ETag sent along still matches: the branch is where it was.
    case notModified
}

public enum SkillUpstreamError: Error, Sendable, Equatable {
    /// GitHub's unauthenticated limit is used up. `retryAfter` is when it
    /// said to come back, when it said.
    case rateLimited(retryAfter: Date?)
    /// The repository or branch does not answer: deleted, renamed away,
    /// private, or emptied.
    case repositoryUnreachable(status: Int)
    case httpStatus(Int)
    case malformedResponse
}

extension SkillUpstreamError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .rateLimited:
            return "GitHub's rate limit for unauthenticated requests is used up. Try again later."
        case let .repositoryUnreachable(status):
            return "The repository could not be reached (HTTP \(status))."
        case let .httpStatus(status):
            return "GitHub returned HTTP \(status)."
        case .malformedResponse:
            return "GitHub returned an unrecognized response."
        }
    }
}

enum SkillUpstreamCommit {
    /// A bare lowercase SHA-1 or SHA-256 object id, or `nil`.
    static func normalized(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.count == 40 || trimmed.count == 64 else { return nil }
        guard trimmed.unicodeScalars.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
            return nil
        }
        return trimmed
    }
}

/// Why a check could not say anything about a skill. Every one of these is
/// "unknown" — none is ever read, or remembered, as "no update".
public enum SkillUpdateUnavailableReason: Sendable, Hashable {
    /// The row names a repository Vibe Bar cannot form a request for.
    case sourceUnknown
    /// The shared copy could not be read, so there is nothing to compare.
    case localCopyUnreadable
    /// The request failed on the way: offline, timed out, cancelled, or an
    /// answer that made no sense.
    case network
    /// The repository or branch does not answer any more.
    case repositoryUnreachable
    /// GitHub's unauthenticated limit; `retryAfter` when it said.
    case rateLimited(retryAfter: Date?)
}

/// What an update check concluded about one repository-backed skill.
public enum SkillUpdateStatus: Sendable, Hashable {
    /// Upstream holds exactly what was installed, and so does the shared copy.
    case upToDate
    /// Upstream changed; the shared copy is still what was installed.
    case updateAvailable
    /// The shared copy was edited; upstream did not change.
    case locallyModified
    /// Both moved. Updating would replace the local edits.
    case locallyModifiedWithUpdate
    /// The repository answered, but no longer holds this skill.
    case upstreamRemoved
    /// A row recorded before update checks existed whose shared copy differs
    /// from upstream: Vibe Bar cannot tell which side changed, so it claims
    /// neither an update nor an edit.
    case baselineUnknown
    case unavailable(SkillUpdateUnavailableReason)

    /// Upstream has content the shared copy lacks.
    public var hasUpstreamChange: Bool {
        self == .updateAvailable || self == .locallyModifiedWithUpdate
    }

    /// Whether "Update" may run with no further confirmation: nothing local
    /// can be lost.
    public var updatesWithoutConfirmation: Bool { self == .updateAvailable }

    /// Whether updating is offered at all, with a confirmation when this is
    /// not `updatesWithoutConfirmation`.
    public var offersUpdate: Bool {
        switch self {
        case .updateAvailable, .locallyModifiedWithUpdate, .baselineUnknown: true
        case .upToDate, .locallyModified, .upstreamRemoved, .unavailable: false
        }
    }

    /// Stable, English contract value for MCP and logs.
    public var contractValue: String {
        switch self {
        case .upToDate: "up_to_date"
        case .updateAvailable: "update_available"
        case .locallyModified: "locally_modified"
        case .locallyModifiedWithUpdate: "locally_modified_with_update"
        case .upstreamRemoved: "upstream_removed"
        case .baselineUnknown: "baseline_unknown"
        case let .unavailable(reason):
            switch reason {
            case .sourceUnknown: "unavailable_source_unknown"
            case .localCopyUnreadable: "unavailable_local_unreadable"
            case .network: "unavailable_network"
            case .repositoryUnreachable: "unavailable_repository_unreachable"
            case .rateLimited: "unavailable_rate_limited"
            }
        }
    }
}

/// What one finished update check says as a whole. "Up to date" is claimed
/// only when every row proved it: a row that could not be checked and a row
/// whose baseline is unknown both make the pass inconclusive.
public enum SkillUpdateCheckSummary: Sendable, Equatable {
    case rateLimited
    case updatesAvailable(Int)
    case inconclusive(unavailable: Int, baselineUnknown: Int)
    case allUpToDate

    public init(states: [SkillUpdateState]) {
        var available = 0
        var unavailable = 0
        var baselineUnknown = 0
        var rateLimited = false
        for state in states {
            switch state.status {
            case .updateAvailable, .locallyModifiedWithUpdate:
                available += 1
            case let .unavailable(reason):
                unavailable += 1
                if case .rateLimited = reason { rateLimited = true }
            case .baselineUnknown:
                baselineUnknown += 1
            case .upToDate, .locallyModified, .upstreamRemoved:
                break
            }
        }
        if rateLimited {
            self = .rateLimited
        } else if available > 0 {
            self = .updatesAvailable(available)
        } else if unavailable > 0 || baselineUnknown > 0 {
            self = .inconclusive(unavailable: unavailable, baselineUnknown: baselineUnknown)
        } else {
            self = .allUpToDate
        }
    }
}

/// What an update check found for one installed, repository-backed skill.
public struct SkillUpdateState: Sendable, Hashable, Identifiable {
    public let id: SkillID
    public let name: String
    /// The shared copy's hash when the check ran.
    public let localHash: String?
    /// The skill's directory hash in the upstream archive, when it was
    /// downloaded this pass. `nil` when the commit had not moved (nothing was
    /// downloaded) or the check could not reach it.
    public let remoteHash: String?
    public let status: SkillUpdateStatus
    /// The commit upstream is at, when known.
    public let upstreamCommit: String?
    public let checkedAt: Date

    public init(
        id: SkillID,
        name: String,
        localHash: String?,
        remoteHash: String?,
        status: SkillUpdateStatus,
        upstreamCommit: String? = nil,
        checkedAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.localHash = localHash
        self.remoteHash = remoteHash
        self.status = status
        self.upstreamCommit = upstreamCommit
        self.checkedAt = checkedAt
    }

    /// Kept for callers that only want the headline: upstream changed.
    public var updateAvailable: Bool { status.hasUpstreamChange }
}

/// The last completed update check, as the service remembers it in memory.
public struct SkillUpdateCheckSnapshot: Sendable {
    public let states: [SkillUpdateState]
    /// When the last check finished; persisted, so it survives a relaunch
    /// even though `states` do not.
    public let checkedAt: Date?
    /// Bumped on every completed check, so a view can tell "new results"
    /// from "same results" without comparing them.
    public let revision: Int

    public init(states: [SkillUpdateState], checkedAt: Date?, revision: Int) {
        self.states = states
        self.checkedAt = checkedAt
        self.revision = revision
    }
}

/// When the opt-in periodic update check may run. Pure: the caller supplies
/// the clock, the jitter, and whether the app is idle.
///
/// The setting is off by default, and nothing here ever *updates* a skill —
/// it decides when to *check*, and updating always waits for a click.
public struct SkillUpdateCheckPolicy: Sendable, Equatable {
    /// Never more often than this, whatever the jitter.
    public static let minimumInterval: TimeInterval = 24 * 60 * 60
    /// Spread so a fleet of Macs launched at nine does not ask GitHub at
    /// nine past nine the next day, all at once.
    public static let maximumJitter: TimeInterval = 2 * 60 * 60

    public let enabled: Bool
    public let lastCheckedAt: Date?
    /// 0…`maximumJitter`, drawn once per cycle by the caller.
    public let jitter: TimeInterval

    public init(enabled: Bool, lastCheckedAt: Date?, jitter: TimeInterval) {
        self.enabled = enabled
        self.lastCheckedAt = lastCheckedAt
        self.jitter = min(max(0, jitter), Self.maximumJitter)
    }

    /// When the next periodic check is due, `nil` while disabled. Any check —
    /// manual or periodic — restarts the interval. A Mac that never checked
    /// waits only the jitter after the driver starts (`enabledAt`), so the
    /// first answer does not take a day, and the setting being switched on is
    /// still not itself a request to go online that second.
    public func nextDueDate(enabledAt: Date) -> Date? {
        guard enabled else { return nil }
        guard let lastCheckedAt else { return enabledAt.addingTimeInterval(jitter) }
        return lastCheckedAt.addingTimeInterval(Self.minimumInterval + jitter)
    }

    public func isDue(now: Date, enabledAt: Date, isIdle: Bool) -> Bool {
        guard isIdle, let due = nextDueDate(enabledAt: enabledAt) else { return false }
        return now >= due
    }
}

/// Drives the opt-in periodic update check. Everything it touches is
/// injected, so "off by default" and "never more often than a day" are
/// testable without a clock or a network.
///
/// The app calls `tick()` on a slow timer; a tick checks only when the
/// setting is on, the app is idle, and the policy says the interval is up.
/// Disabling forgets the cycle, so turning the setting back on starts a
/// fresh, jittered wait rather than firing at once.
public actor SkillPeriodicUpdateChecker {
    public typealias Check = @Sendable () async -> Void
    public typealias LastCheckedAt = @Sendable () async -> Date?

    private let check: Check
    private let lastCheckedAt: LastCheckedAt
    private let isIdle: @Sendable () -> Bool
    private let now: @Sendable () -> Date
    private let drawJitter: @Sendable () -> TimeInterval

    private var enabled = false
    private var enabledAt: Date?
    /// The last-check time the current jitter was drawn for; a new check
    /// draws a new one.
    private var jitterAnchor: Date??
    private var jitter: TimeInterval = 0
    private(set) public var checksStarted = 0

    public init(
        check: @escaping Check,
        lastCheckedAt: @escaping LastCheckedAt,
        isIdle: @escaping @Sendable () -> Bool,
        now: @escaping @Sendable () -> Date = { Date() },
        jitter: @escaping @Sendable () -> TimeInterval = {
            TimeInterval.random(in: 0...SkillUpdateCheckPolicy.maximumJitter)
        }
    ) {
        self.check = check
        self.lastCheckedAt = lastCheckedAt
        self.isIdle = isIdle
        self.now = now
        self.drawJitter = jitter
    }

    public func setEnabled(_ isOn: Bool) {
        guard isOn != enabled else { return }
        enabled = isOn
        enabledAt = isOn ? now() : nil
        jitterAnchor = nil
    }

    public var isEnabled: Bool { enabled }

    /// Runs a check when one is due. Returns whether it did.
    @discardableResult
    public func tick() async -> Bool {
        guard enabled, let enabledAt else { return false }
        let last = await lastCheckedAt()
        if jitterAnchor != .some(last) {
            jitterAnchor = .some(last)
            jitter = drawJitter()
        }
        let policy = SkillUpdateCheckPolicy(enabled: enabled, lastCheckedAt: last, jitter: jitter)
        guard policy.isDue(now: now(), enabledAt: enabledAt, isIdle: isIdle()) else { return false }
        checksStarted += 1
        await check()
        return true
    }
}
