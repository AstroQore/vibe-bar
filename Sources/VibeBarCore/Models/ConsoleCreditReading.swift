import Foundation

/// Preserve a last reading when the current session cannot be determined.
package struct ConsoleCreditReading: Sendable {
    package private(set) var credits: APICredits?
    package private(set) var failure: APICreditReadFailure?
    private var sessionIdentity: Int?
    private var lastAttemptAt: Date?
    private var consecutiveFailures = 0

    package init() {}

    package func isDueForAutomaticRefresh(intervalSeconds: Int, now: Date = Date()) -> Bool {
        guard let lastAttemptAt else { return true }
        let interval = TimeInterval(max(60, intervalSeconds))
        // Match the scheduler's timer tolerance so a coalesced tick can
        // still refresh on the next interval after a successful read.
        let delay = consecutiveFailures == 0
            ? interval - min(30, interval * 0.1)
            : interval * Double(1 << consecutiveFailures)
        return now.timeIntervalSince(lastAttemptAt) >= delay
    }

    package mutating func record(_ observation: ConsoleCreditObservation, startedAt: Date = Date()) {
        switch observation.session {
        case let .identified(identity):
            if identity != sessionIdentity { credits = nil }
            sessionIdentity = identity
        case .removed:
            credits = nil
            sessionIdentity = nil
        case .unknown:
            break
        }
        lastAttemptAt = startedAt
        switch observation.result {
        case let .success(newCredits):
            credits = newCredits
            failure = nil
            consecutiveFailures = 0
        case let .failure(error):
            failure = error
            // The console was never asked, so there is nothing to back off from.
            if case .exitRegionBlocked = error { break }
            consecutiveFailures = min(3, consecutiveFailures + 1)
        }
    }
}

/// The session identity is process-local and stays outside the credit model.
package struct ConsoleCreditObservation: Sendable {
    enum Session: Sendable {
        case identified(Int)
        case removed
        case unknown
    }

    package let result: Result<APICredits, APICreditReadFailure>
    let session: Session

    /// The read `ExitRegionGuard` refused, or nil when it may go ahead.
    package static func refusal(_ decision: ExitRegionDecision) -> Self? {
        guard case let .blocked(country, allowed) = decision else { return nil }
        return Self(result: .failure(.exitRegionBlocked(country: country, allowed: allowed)), session: .unknown)
    }
}
