import Foundation

/// The hosted-relay part of creating a group, as the first-Mac sheet shows it.
public struct DeviceSyncOfficialState: Sendable, Equatable {
    /// A decision the control plane left to the person.
    public enum Decision: Sendable, Equatable {
        /// `409 workspace_exists`: pair from a Mac already in the group, or make another.
        case workspaceExists
        /// `503 pending_reconciliation`: wait, or start a new attempt.
        case newAttempt
    }

    /// The GitHub user name of the sign-in kept for this control plane.
    public var account: String?
    /// Regions, fastest first once timed.
    public var regions: [RelayRegionTiming] = []
    public var measuring = false
    public var selectedRegion: String?
    public var decision: Decision?
    public var failure: ControlPlaneError?
    /// The group made on the hosted relay, for the sheet's last step.
    public var created: DeviceSyncCreatedGroup?
    /// The region can no longer change for this creation: a relay
    /// credential was issued, or the server bound the request id to a node
    /// the list does not offer.
    public var regionFixed = false
    /// A Retry pressed before the server's `Retry-After` waits until then.
    public var waitingUntil: Date?

    public init(account: String? = nil) { self.account = account }

    /// A choice is offered only when there is one to make.
    public var showsRegionChoice: Bool { regions.count > 1 }

    public var region: RelayRegionTiming? {
        regions.first { $0.region.id == selectedRegion } ?? regions.first
    }

    /// The last creation stopped on a busy or unreachable server: pressing
    /// the button again resends the same request id.
    public var offersRetry: Bool {
        guard !regions.isEmpty else { return false }
        switch failure {
        // `409 token_conflict`: two issuances crossed; the same id again
        // gets the newest credential.
        case .unavailable, .network, .tokenConflict: return true
        default: return false
        }
    }
}

public struct DeviceSyncCreatedGroup: Sendable, Equatable {
    public let group: String
    public let relay: String
    /// The relay's operator paused the group before it was finished; it
    /// finishes by itself once resumed.
    public let paused: Bool

    public init(group: String, relay: String, paused: Bool = false) {
        self.group = group
        self.relay = relay
        self.paused = paused
    }
}

public extension RelayRegionTiming {
    /// "East Asia · 38 ms", or that it did not answer.
    var label: String {
        guard let milliseconds else { return L10n.Settings.DeviceSync.First.Official.unreachable(region: region.name) }
        return L10n.Settings.DeviceSync.First.Official.latency(region: region.name, milliseconds: milliseconds)
    }
}

public extension ControlPlaneError {
    /// What happened and what to do, for the first-Mac sheet. `regions`
    /// names the node a region mismatch refers to.
    func message(regions: [RelayRegionTiming] = []) -> String {
        switch self {
        case .workspaceExists: L10n.Settings.DeviceSync.Official.Error.workspaceExists
        case .pendingReconciliation: L10n.Settings.DeviceSync.Official.Error.pending
        case .workspaceLimit: L10n.Settings.DeviceSync.Official.Error.limit
        case .accessClosed: L10n.Settings.DeviceSync.Official.Error.accessClosed
        case let .regionMismatch(id):
            if let name = regions.first(where: { $0.region.id == id })?.region.name {
                L10n.Settings.DeviceSync.Official.Error.regionMismatch(region: name)
            } else {
                // Not offered: Create Group sends the id without a region,
                // which keeps the node the server saved for it.
                L10n.Settings.DeviceSync.Official.Error.regionMismatchUnlisted(region: id)
            }
        case .unknownRegion: L10n.Settings.DeviceSync.Official.Error.unknownRegion
        case .rateLimited: L10n.Settings.DeviceSync.Official.Error.rateLimited
        case .unauthorized, .invalidGrant: L10n.Settings.DeviceSync.Official.Error.signedOut
        case .signInFailed, .invalidCallback: L10n.Settings.DeviceSync.Official.Error.signInFailed
        case .workspaceSuspended: L10n.Settings.DeviceSync.Error.suspended
        case .noRegions: L10n.Settings.DeviceSync.Official.Error.noRegions
        case .invalidAddress: L10n.Settings.DeviceSync.First.Official.controlAddressInvalid
        case .unavailable, .network, .invalidResponse, .httpStatus, .notFound:
            L10n.Settings.DeviceSync.Official.Error.unavailable
        case .tokenConflict, .forbidden, .invalidRequest, .keychain: L10n.Settings.DeviceSync.Error.unexpected
        case .signInCancelled: ""
        }
    }
}
