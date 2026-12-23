import Foundation

// What the device sync surfaces say and when. Pure and tested; every word is
// derived on demand, so nothing here outlives a language change.

/// Where this Mac stands, for choosing what a surface shows.
public enum DeviceSyncStage: Sendable, Equatable {
    /// Cost Privacy Mode is on. Nothing syncs and nothing can be set up.
    case paused
    case notSetUp
    /// A join is waiting to be approved on another device.
    case joining
    /// A recovery was started and left before it took the group over.
    case recovering
    case member

    public init(_ presentation: DeviceSyncPresentation, privacyMode: Bool) {
        let status = presentation.status
        if privacyMode {
            self = .paused
        } else if status.details.contains(where: \.isLocal) {
            self = .member
        } else if presentation.verification != nil {
            self = .joining
        } else if DeviceSyncIssue(status.local) != nil || presentation.finishing != nil {
            // A creation still being finished is the group, waiting: its
            // way out is leaving, and it offers no second creation.
            self = .member
        } else if status.local == .unknown {
            self = .recovering
        } else {
            self = .notSetUp
        }
    }
}

public extension DeviceSyncPresentation {
    /// Whether this Mac is in a group, reachable or not: what puts the
    /// Devices page in the popover.
    var isMember: Bool { DeviceSyncStage(self, privacyMode: false) == .member }

    /// The last time this Mac and the relay agreed: a sync that finished, or
    /// this Mac's own report as it came back from the relay.
    var lastSync: Date? {
        let reported = status.details.first(where: \.isLocal)?.at.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        return [reported, lastManualSync].compactMap { $0 }.max()
    }
}

/// Something about this Mac's membership that a person should read.
public enum DeviceSyncIssue: Sendable, Equatable {
    case keysUnreadable, removed, relayUnreachable, identityInUse, conflict, catchingUp
    /// The relay's operator paused the group. It resumes by itself.
    case suspended

    public enum Remedy: Sendable, Equatable { case none, retry, leave }

    public init?(_ state: SyncDeviceState) {
        switch state {
        case .keysUnavailable: self = .keysUnreadable
        case .rejected, .revoked: self = .removed
        case .relayUnreachable: self = .relayUnreachable
        case .identityInUse: self = .identityInUse
        case .conflict: self = .conflict
        case .incomplete: self = .catchingUp
        case .suspended: self = .suspended
        case .current, .asleep, .stale, .unknown, .notConfigured: return nil
        }
    }

    /// An unreachable relay, a running catch-up and a paused group settle by themselves.
    public var needsAttention: Bool { ![.catchingUp, .relayUnreachable, .suspended].contains(self) }

    public var remedy: Remedy {
        switch self {
        case .keysUnreadable, .relayUnreachable: .retry
        case .removed, .identityInUse, .conflict: .leave
        case .catchingUp, .suspended: .none
        }
    }

    public var title: String {
        switch self {
        case .keysUnreadable: L10n.Settings.DeviceSync.Issue.Keys.title
        case .removed: L10n.Settings.DeviceSync.Issue.Removed.title
        case .relayUnreachable: L10n.Settings.DeviceSync.Issue.Relay.title
        case .identityInUse: L10n.Settings.DeviceSync.Issue.Identity.title
        case .conflict: L10n.Settings.DeviceSync.Issue.Conflict.title
        case .catchingUp: L10n.Settings.DeviceSync.Issue.Incomplete.title
        case .suspended: L10n.Settings.DeviceSync.Issue.Suspended.title
        }
    }

    public var detail: String {
        switch self {
        case .keysUnreadable: L10n.Settings.DeviceSync.Issue.Keys.detail
        case .removed: L10n.Settings.DeviceSync.Issue.Removed.detail
        case .relayUnreachable: L10n.Settings.DeviceSync.Issue.Relay.detail
        case .identityInUse: L10n.Settings.DeviceSync.Issue.Identity.detail
        case .conflict: L10n.Settings.DeviceSync.Issue.Conflict.detail
        case .catchingUp: L10n.Settings.DeviceSync.Issue.Incomplete.detail
        case .suspended: L10n.Settings.DeviceSync.Issue.Suspended.detail
        }
    }
}

/// One device as a person sees it.
public struct DeviceSyncDevice: Sendable, Equatable, Identifiable {
    public enum Status: Sendable, Equatable {
        case upToDate, asleep, notSeenLately, catchingUp, needsAttention, removed
        /// Nothing heard yet this session: only the last-seen time says
        /// anything, and it is no reason for concern.
        case unheard
        /// This Mac only.
        case offline, waiting
        /// This Mac only: the relay's operator paused the group.
        case paused

        public init(_ state: SyncDeviceState, isLocal: Bool) {
            switch state {
            case .current: self = .upToDate
            case .incomplete: self = .catchingUp
            case .revoked, .rejected: self = .removed
            case .conflict, .identityInUse, .keysUnavailable: self = .needsAttention
            case .relayUnreachable: self = isLocal ? .offline : .unheard
            case .suspended: self = isLocal ? .paused : .unheard
            case .asleep: self = isLocal ? .waiting : .asleep
            case .stale: self = isLocal ? .waiting : .notSeenLately
            case .unknown, .notConfigured: self = isLocal ? .waiting : .unheard
            }
        }

        public var label: String? {
            switch self {
            case .upToDate: L10n.Settings.DeviceSync.State.current
            case .asleep: L10n.Settings.DeviceSync.State.asleep
            case .notSeenLately: L10n.Settings.DeviceSync.State.stale
            case .catchingUp: L10n.Settings.DeviceSync.State.incomplete
            case .needsAttention: L10n.Status.Overview.needsAttention
            case .removed: L10n.Settings.DeviceSync.State.removed
            case .unheard: nil
            case .offline: L10n.Settings.DeviceSync.State.offline
            case .waiting: L10n.Settings.DeviceSync.State.waiting
            case .paused: L10n.Settings.DeviceSync.Summary.paused
            }
        }
    }

    public enum Platform: Sendable, Equatable {
        case mac, linux, windows, phone
        case other(String)

        init?(_ wire: String?) {
            guard let wire, !wire.isEmpty else { return nil }
            switch wire.lowercased() {
            case "macos", "darwin": self = .mac
            case "linux": self = .linux
            case "windows": self = .windows
            case "ios", "ipados": self = .phone
            default: self = .other(wire)
            }
        }

        public var name: String {
            switch self {
            case .mac: "macOS"
            case .linux: "Linux"
            case .windows: "Windows"
            case .phone: "iOS"
            case let .other(name): name
            }
        }
    }

    public let id: String
    public let isLocal: Bool
    public let status: Status
    public let platform: Platform?
    public let version: String?
    /// What its roster entry allows; nil before the roster said.
    public let role: SyncDeviceRole?
    /// By the device's own clock: for display only.
    public let lastSeen: Date?
    private let reportedName: String?
    private let sharesName: Bool

    private init(_ info: SyncDeviceInfo, sharesName: Bool) {
        id = info.id
        isLocal = info.isLocal
        status = Status(info.state, isLocal: info.isLocal)
        platform = Platform(info.platform)
        version = info.version.flatMap { $0.isEmpty ? nil : $0 }
        role = info.role
        lastSeen = info.at.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        reportedName = Self.name(info)
        self.sharesName = sharesName
    }

    private static func name(_ info: SyncDeviceInfo) -> String? {
        info.name.flatMap { $0.isEmpty ? nil : $0 }
    }

    public var shortID: String { String(id.prefix(4)).uppercased() }

    public var name: String {
        guard let reportedName else {
            return isLocal ? L10n.Settings.DeviceSync.thisMac : L10n.Settings.DeviceSync.unnamedDevice(id: shortID)
        }
        return sharesName ? "\(reportedName) (\(shortID))" : reportedName
    }

    /// "macOS · Vibe Bar 1.11.0", or what is known of it. A probe reports
    /// its own version, not Vibe Bar's.
    public var detail: String? {
        guard let platform else { return nil }
        guard let version else { return platform.name }
        if role == .writer { return L10n.Settings.Remote.machineDetail(platform: platform.name, version: version) }
        return L10n.Settings.DeviceSync.deviceDetail(platform: platform.name, version: version)
    }

    /// The tag beside the name for a device that cannot do everything a Mac
    /// can; nil for a full device.
    public var roleLabel: String? {
        switch role {
        case .writer: L10n.Settings.DeviceSync.Role.writer
        case .viewer: L10n.Settings.DeviceSync.Role.viewer
        case .full, .source, nil: nil
        }
    }

    /// Without removed devices that have nothing left to show for the last
    /// thirty days.
    public static func withUsage(_ devices: [Self], _ usage: [String: DeviceUsageTotals]) -> [Self] {
        devices.filter { $0.status != .removed || $0.isLocal || (usage[$0.id]?.last30Days.requests ?? 0) > 0 }
    }

    /// This Mac, then the others by name, then the removed ones.
    public static func list(_ snapshot: SyncDeviceSnapshot) -> [Self] {
        let names = Dictionary(grouping: snapshot.details.compactMap(name), by: { $0 })
        func rank(_ device: Self) -> Int { device.isLocal ? 0 : device.status == .removed ? 2 : 1 }
        return snapshot.details
            .map { info in Self(info, sharesName: name(info).map { names[$0, default: []].count > 1 } ?? false) }
            .sorted { lhs, rhs in
                if rank(lhs) != rank(rhs) { return rank(lhs) < rank(rhs) }
                let order = (lhs.reportedName ?? "~").localizedStandardCompare(rhs.reportedName ?? "~")
                return order == .orderedSame ? lhs.id < rhs.id : order == .orderedAscending
            }
    }
}

/// The setup sheets, for wording an error after what the person was doing.
public enum DeviceSyncFlow: String, Sendable, CaseIterable, Identifiable {
    case join, add, first, recover

    public var id: String { rawValue }
}

public extension DeviceSyncFailure {
    /// What happened and what to do, in one or two sentences.
    func message(during flow: DeviceSyncFlow? = nil) -> String {
        switch (self, flow) {
        case (.disabled, _): L10n.Settings.DeviceSync.Error.disabled
        case (.invalidInput, .join): L10n.Settings.DeviceSync.Error.invalidCode
        case (.invalidInput, .first): L10n.Settings.DeviceSync.Error.invalidCredential
        case (.invalidInput, .recover): L10n.Settings.DeviceSync.Error.invalidRecovery
        case (.invalidInput, _): L10n.Settings.DeviceSync.Error.invalidInput
        case (.verificationMismatch, _): L10n.Settings.DeviceSync.Error.verificationMismatch
        case (.recoveryNotConfirmed, _): L10n.Settings.DeviceSync.Error.recoveryNotConfirmed
        case (.invitationExpired, _): L10n.Settings.DeviceSync.Error.invitationExpired
        case (.credentialsUnavailable, _): L10n.Settings.DeviceSync.Error.credentialsUnavailable
        case (.permissionDenied, .first): L10n.Settings.DeviceSync.Error.refusedCredential
        case (.permissionDenied, .recover): L10n.Settings.DeviceSync.Error.refusedRecovery
        case (.permissionDenied, _): L10n.Settings.DeviceSync.Error.permissionDenied
        case (.identityInUse, _): L10n.Settings.DeviceSync.Error.identityInUse
        case (.conflict, .join): L10n.Settings.DeviceSync.Error.usedCode
        case (.conflict, _): L10n.Settings.DeviceSync.Error.conflict
        case (.relayUnavailable, _): L10n.Settings.DeviceSync.Error.relayUnavailable
        case (.suspended, _): L10n.Settings.DeviceSync.Error.suspended
        case (.storage, _): L10n.Settings.DeviceSync.Error.storage
        case (.unexpected, .join): L10n.Settings.DeviceSync.Error.unexpectedCode
        case (.unexpected, _): L10n.Settings.DeviceSync.Error.unexpected
        }
    }
}

/// How long a pairing code has left.
public struct DeviceSyncCountdown: Sendable, Equatable {
    public static let lifetime: TimeInterval = 600

    public let deadline: Date

    public init(from start: Date, lifetime: TimeInterval = Self.lifetime) {
        deadline = start.addingTimeInterval(lifetime)
    }

    public func isExpired(at now: Date) -> Bool { now >= deadline }

    /// "9:41", counting every begun second.
    public func text(at now: Date) -> String {
        let seconds = Int(min(5999, max(0, deadline.timeIntervalSince(now).rounded(.up))))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// What people paste and type, made into what the engine takes.
public enum DeviceSyncInput {
    /// A pairing code, with the line breaks a chat app may have put in it.
    /// `nil` when it cannot be one.
    public static func invitation(_ text: String) -> String? {
        let code = compact(text).uppercased()
        return code.hasPrefix("VB2-") && code.utf8.count > 60 ? code : nil
    }

    public static func recoveryKey(_ text: String) -> String? {
        let key = compact(text).uppercased()
        return key.isEmpty ? nil : key
    }

    public static func groupID(_ text: String) -> String? {
        UUID(uuidString: compact(text))?.uuidString.lowercased()
    }

    /// An https address; the scheme and a trailing slash are forgiven.
    public static func relay(_ text: String) -> SyncRelayOrigin? {
        var address = compact(text).lowercased()
        guard !address.isEmpty else { return nil }
        if !address.contains("://") { address = "https://" + address }
        while address.hasSuffix("/") { address.removeLast() }
        return try? SyncRelayOrigin(address)
    }

    /// A name for this Mac that the group accepts.
    public static func deviceName(_ text: String) -> String? {
        let scalars = text.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && $0.properties.generalCategory != .format
        }
        let name = String(String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines).prefix(60))
        return name.isEmpty ? nil : name
    }

    /// The file `add-v2-first-device` writes, canonical or pretty-printed.
    public static func credential(_ text: String) -> SyncFirstDeviceCredential? {
        let data = Data(text.trimmingCharacters(in: .whitespacesAndNewlines).utf8)
        if let credential = try? SyncFirstDeviceCredential(canonicalJSON: data) { return credential }
        guard let object = try? JSONDecoder().decode([String: String].self, from: data),
              Set(object.keys) == ["workspace", "device", "token"],
              let canonical = try? SyncJSON.object(Dictionary(uniqueKeysWithValues: object.map {
                  (SyncJSONKey($0.key), .string($0.value))
              })).encoded()
        else { return nil }
        return try? SyncFirstDeviceCredential(canonicalJSON: canonical)
    }

    /// What the relay's administrator runs for the first Mac. Public keys
    /// only, so it is safe to show and to copy.
    public static func firstDeviceCommand(group: String?, signing: String, agreement: String) -> String {
        "vibebar-relay-admin add-v2-first-device --workspace \(group ?? "<workspace id>") "
            + "--signing-public-key \(signing) --agreement-public-key \(agreement) --output first-device.json"
    }

    private static func compact(_ text: String) -> String {
        String(text.unicodeScalars.filter {
            !CharacterSet.whitespacesAndNewlines.contains($0) && $0.properties.generalCategory != .format
        })
    }
}

/// The device choice on the Usage page.
public struct UsageDeviceFilter: Sendable, Equatable {
    public let devices: [DeviceSyncDevice]

    public init(devices: [DeviceSyncDevice] = []) { self.devices = devices }

    /// One device needs no choice.
    public var isVisible: Bool { devices.count > 1 }

    public func selection(for device: DeviceSyncDevice) -> UsageDeviceSelection {
        device.isLocal ? .local : .devices([device.id])
    }

    public func includes(_ device: DeviceSyncDevice, in selection: UsageDeviceSelection) -> Bool {
        switch selection {
        case .all: true
        case .local: device.isLocal
        case let .devices(ids): ids.contains(device.id)
        }
    }

    /// The selection, or everything once the device it named is gone.
    public func valid(_ selection: UsageDeviceSelection) -> UsageDeviceSelection {
        guard isVisible else { return .all }
        return devices.contains { includes($0, in: selection) } ? selection : .all
    }

    public func title(for selection: UsageDeviceSelection) -> String {
        guard selection != .all else { return L10n.Common.all }
        return devices.first { includes($0, in: selection) }?.name ?? L10n.Common.all
    }

    /// What the Usage page's numbers cover, under its title.
    public func subtitle(for selection: UsageDeviceSelection) -> String {
        guard isVisible else { return L10n.Workbench.Page.UsageStats.subtitle }
        switch valid(selection) {
        case .all:
            // Removed devices keep their history but are not counted as the group's.
            return L10n.Workbench.Page.UsageStats.allDevices(count: devices.count { $0.isLocal || $0.status != .removed })
        case .local: return L10n.Workbench.Page.UsageStats.subtitle
        case .devices:
            let shown = devices.filter { includes($0, in: selection) }
            if shown.count == 1, shown[0].isLocal { return L10n.Workbench.Page.UsageStats.subtitle }
            return L10n.Workbench.Page.UsageStats.oneDevice(device: title(for: selection))
        }
    }

    /// The names request rows carry, by device id: empty when every row in
    /// view comes from one device.
    public func rowNames(in selection: UsageDeviceSelection) -> [String: String] {
        let shown = devices.filter { includes($0, in: selection) }
        guard shown.count > 1 else { return [:] }
        return Dictionary(uniqueKeysWithValues: shown.map { ($0.id, $0.name) })
    }
}
