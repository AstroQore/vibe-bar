import Foundation

public enum DeviceSyncLibraryError: Error, Equatable, Sendable {
    case invalidContent, tooLarge, unavailable, changed, busy, confirmationRequired, conflict
}

public enum DeviceSyncLibraryNotice: Error, Equatable, Sendable {
    case linkedSource, managedSource
    case symbolicLink(path: String)
}

public enum DeviceSyncLibraryScope: String, Codable, CaseIterable, Sendable {
    case skills, instructions, settings
}

public struct DeviceSyncLibraryPreferences: Codable, Equatable, Sendable {
    public var skills: Bool
    public var instructions: Bool
    public var settings: Bool

    public init(skills: Bool = false, instructions: Bool = false, settings: Bool = false) {
        self.skills = skills
        self.instructions = instructions
        self.settings = settings
    }

    public subscript(scope: DeviceSyncLibraryScope) -> Bool {
        switch scope {
        case .skills: skills
        case .instructions: instructions
        case .settings: settings
        }
    }
}

public enum DeviceSyncLibrarySetting: String, Codable, CaseIterable, Sendable {
    case language, displayMode, popoverDensity, menuBarTextEnabled, skillsShowBuiltIn, menuBarColorBasis
}

public enum DeviceSyncLibrarySettingValue: Equatable, Sendable {
    case language(AppLanguage)
    case displayMode(DisplayMode)
    case popoverDensity(PopoverDensity)
    case menuBarColorBasis(MenuBarColorBasis)
    case toggle(Bool)

    public var identifier: String {
        switch self {
        case let .language(value): value.rawValue
        case let .displayMode(value): value.rawValue
        case let .popoverDensity(value): value.rawValue
        case let .menuBarColorBasis(value): value.rawValue
        case let .toggle(value): value ? "true" : "false"
        }
    }
}

public struct DeviceSyncLibrarySettingDiff: Equatable, Sendable {
    public let local: DeviceSyncLibrarySettingValue?
    public let remote: DeviceSyncLibrarySettingValue

    public init(local: DeviceSyncLibrarySettingValue?, remote: DeviceSyncLibrarySettingValue) {
        self.local = local
        self.remote = remote
    }
}

public enum DeviceSyncLibraryItemID: Hashable, Codable, Sendable {
    case skill(String)
    case instructions
    case setting(DeviceSyncLibrarySetting)

    public var scope: DeviceSyncLibraryScope {
        switch self {
        case .skill: .skills
        case .instructions: .instructions
        case .setting: .settings
        }
    }

    public var identifier: String {
        switch self {
        case let .skill(name): "skill/" + name
        case .instructions: "instructions"
        case let .setting(key): "settings/" + key.rawValue
        }
    }
}

public enum DeviceSyncLibraryRelation: String, Codable, Sendable {
    case same, remoteAhead, localAhead, conflict, remoteOnly, localOnly
}

public struct DeviceSyncLibrarySelection: Equatable, Sendable {
    public let item: DeviceSyncLibraryItemID
    public let deviceID: String
    public let hash: String

    public init(item: DeviceSyncLibraryItemID, deviceID: String, hash: String) {
        self.item = item
        self.deviceID = deviceID
        self.hash = hash
    }
}

public struct DeviceSyncLibraryFileDiff: Equatable, Sendable {
    public let added: [String]
    public let removed: [String]
    public let modified: [String]

    public init(added: [String] = [], removed: [String] = [], modified: [String] = []) {
        self.added = added
        self.removed = removed
        self.modified = modified
    }
}

public struct DeviceSyncLibraryCandidate: Equatable, Sendable {
    public let selection: DeviceSyncLibrarySelection
    public let isLeading: Bool
    public let files: DeviceSyncLibraryFileDiff?
    public let sections: [DeviceSyncLibrarySectionConflict]
    public let sectionChoices: [String: DeviceSyncLibrarySectionChoice]
    public let setting: DeviceSyncLibrarySettingDiff?
    public let modifiedAt: Date?

    public init(selection: DeviceSyncLibrarySelection, isLeading: Bool,
                files: DeviceSyncLibraryFileDiff? = nil, sections: [DeviceSyncLibrarySectionConflict] = [],
                setting: DeviceSyncLibrarySettingDiff? = nil, modifiedAt: Date? = nil, sectionChoices: [String: DeviceSyncLibrarySectionChoice] = [:]) {
        self.selection = selection
        self.isLeading = isLeading
        self.files = files
        self.sections = sections
        self.sectionChoices = sectionChoices
        self.setting = setting
        self.modifiedAt = modifiedAt
    }
}

public struct DeviceSyncLibraryItem: Equatable, Sendable, Identifiable {
    public let id: DeviceSyncLibraryItemID
    public let relation: DeviceSyncLibraryRelation
    public let localHash: String?
    public let candidates: [DeviceSyncLibraryCandidate]
    public let removedBy: Set<String>
    public let unrelatedDeviceIDs: Set<String>
    public let localModifiedAt: Date?
    public let notice: DeviceSyncLibraryNotice?
    public let needsUpdateDecision: Bool
    public let needsConfirmation: Bool
    public let dismissed: Bool
    public let issue: DeviceSyncLibraryError?

    public init(id: DeviceSyncLibraryItemID, relation: DeviceSyncLibraryRelation, localHash: String? = nil,
                candidates: [DeviceSyncLibraryCandidate] = [], removedBy: Set<String> = [],
                needsConfirmation: Bool = false, dismissed: Bool = false, issue: DeviceSyncLibraryError? = nil,
                localModifiedAt: Date? = nil, notice: DeviceSyncLibraryNotice? = nil, needsUpdateDecision: Bool = false,
                unrelatedDeviceIDs: Set<String> = []) {
        self.id = id
        self.relation = relation
        self.localHash = localHash
        self.candidates = candidates
        self.removedBy = removedBy
        self.unrelatedDeviceIDs = unrelatedDeviceIDs
        self.needsConfirmation = needsConfirmation
        self.dismissed = dismissed
        self.issue = issue
        self.localModifiedAt = localModifiedAt
        self.notice = notice
        self.needsUpdateDecision = needsUpdateDecision
    }

    public var isPending: Bool {
        !attentionItems.isEmpty
    }

    var removalActions: (remove: DeviceSyncLibraryAction, keep: DeviceSyncLibraryAction)? {
        guard case .skill = id, let localHash, !removedBy.isEmpty, issue == nil, notice == nil else { return nil }
        return (.removeLocal(id, expectedLocalHash: localHash, devices: removedBy),
                .acknowledgeRemoval(id, devices: removedBy))
    }
}

public struct DeviceSyncLibraryActivity: Codable, Equatable, Sendable, Identifiable {
    public enum Action: String, Codable, Sendable { case install, update, adopt, keepBoth, merge }

    public let id: UUID
    public let time: Date
    public let sourceDeviceID: String
    public let item: DeviceSyncLibraryItemID
    public let action: Action
    public let backupURL: URL?
    public let automatic: Bool
    public let undone: Bool

    public init(id: UUID = UUID(), time: Date, sourceDeviceID: String, item: DeviceSyncLibraryItemID,
                action: Action, backupURL: URL? = nil, automatic: Bool = false, undone: Bool = false) {
        self.id = id
        self.time = time
        self.sourceDeviceID = sourceDeviceID
        self.item = item
        self.action = action
        self.backupURL = backupURL
        self.automatic = automatic
        self.undone = undone
    }
}

public struct DeviceSyncLibraryScopeStatus: Equatable, Sendable {
    public let enabled: Bool
    public let lastPublished: Date?
    public let lastReceived: Date?
    public let items: [DeviceSyncLibraryItem]
    public let issue: DeviceSyncLibraryError?
    public let failure: DeviceSyncFailure?
    /// Skills the person took out of sync on this Mac.
    public let excludedSkills: Set<String>

    public init(enabled: Bool, lastPublished: Date? = nil, lastReceived: Date? = nil,
                items: [DeviceSyncLibraryItem] = [], issue: DeviceSyncLibraryError? = nil,
                excludedSkills: Set<String> = [], failure: DeviceSyncFailure? = nil) {
        self.enabled = enabled
        self.lastPublished = lastPublished
        self.lastReceived = lastReceived
        self.items = items
        self.issue = issue
        self.failure = failure
        self.excludedSkills = excludedSkills
    }

    public var itemCount: Int { items.count }
    var effectiveFailure: DeviceSyncFailure? { failure ?? issue.map(DeviceSyncFailure.init) }

    public var pendingCount: Int {
        enabled ? items.flatMap(\.attentionItems).count + (effectiveFailure == nil ? 0 : 1) : 0
    }
}

public struct DeviceSyncLibraryStatus: Equatable, Sendable {
    public let scopes: [DeviceSyncLibraryScope: DeviceSyncLibraryScopeStatus]
    public let activities: [DeviceSyncLibraryActivity]
    public let canUndo: Bool
    public let localDeviceID: String?

    /// Demo and preview callers can supply synthetic rows and activities.
    public init(scopes: [DeviceSyncLibraryScope: DeviceSyncLibraryScopeStatus] = [:],
                activities: [DeviceSyncLibraryActivity] = [], canUndo: Bool = false, localDeviceID: String? = nil) {
        self.scopes = scopes
        self.activities = activities
        self.canUndo = canUndo
        self.localDeviceID = localDeviceID
    }
}

public enum DeviceSyncLibraryAction: Equatable, Sendable {
    case confirmInstall(DeviceSyncLibrarySelection)
    case adopt(DeviceSyncLibrarySelection, expectedLocalHash: String?)
    case keepLocal(DeviceSyncLibraryItemID, expectedHash: String?, remoteHashes: Set<String>)
    case keepBoth(DeviceSyncLibrarySelection)
    case deferInstall(DeviceSyncLibraryItemID, remoteHashes: Set<String>)
    case acknowledgeRemoval(DeviceSyncLibraryItemID, devices: Set<String>)
    case removeLocal(DeviceSyncLibraryItemID, expectedLocalHash: String, devices: Set<String>)
    case resolveInstructions(DeviceSyncLibrarySelection, expectedLocalHash: String?, choices: [String: DeviceSyncLibrarySectionChoice])
    case undo(UUID)
    case excludeSkill(String, Bool)
    case preferences(DeviceSyncLibraryPreferences)
}

public protocol DeviceSyncLibraryControlling: Sendable {
    func statuses() async -> AsyncStream<DeviceSyncLibraryStatus>
    func perform(_ action: DeviceSyncLibraryAction) async throws
}

public struct DeviceSyncLibraryPreview: DeviceSyncLibraryControlling {
    private let status: DeviceSyncLibraryStatus
    public init(status: DeviceSyncLibraryStatus) { self.status = status }

    public func statuses() async -> AsyncStream<DeviceSyncLibraryStatus> {
        AsyncStream { continuation in
            continuation.yield(status)
            continuation.finish()
        }
    }

    public func perform(_ action: DeviceSyncLibraryAction) async throws {
        try Task.checkCancellation()
    }
}
