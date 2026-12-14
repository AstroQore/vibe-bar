import Foundation

// The list of what waits on the person, as Settings › Device Sync shows it:
// grouped by kind of data, each row naming the object, what happened, on
// which device, both sides of a conflict and the choices. Pure words over
// `DeviceSyncPresentation.attentionItems`; the App derives it once per change
// and only lays it out.

/// One kind of data's pending items.
public struct DeviceSyncAttentionGroup: Sendable, Equatable, Identifiable {
    public let range: DeviceSyncRange
    public let rows: [DeviceSyncAttentionRow]

    public var id: String { range.rawValue }
    public var title: String { DeviceSyncRangeRow.title(range) }

    /// Groups in the order the items come (Core sorts them by range).
    public static func groups(_ items: [DeviceSyncAttentionItem], names: [String: String]) -> [Self] {
        var order: [DeviceSyncRange] = []
        var rows: [DeviceSyncRange: [DeviceSyncAttentionRow]] = [:]
        for item in items {
            if rows[item.category] == nil { order.append(item.category) }
            rows[item.category, default: []].append(DeviceSyncAttentionRow(item, names: names))
        }
        return order.map { Self(range: $0, rows: rows[$0] ?? []) }
    }
}

/// One pending item, in words.
public struct DeviceSyncAttentionRow: Sendable, Equatable, Identifiable {
    /// Where the item is decided outside the list.
    public enum Place: Sendable, Equatable {
        case skill(String)
        case instructions
        case setting(DeviceSyncLibrarySetting)
        case range(DeviceSyncRange)
    }

    /// One side of a skill or AGENTS.md: whose, when it last changed and,
    /// for another device's, which files differ from this Mac's.
    public struct Version: Sendable, Equatable, Identifiable {
        public let id: String
        public let device: String
        public let isLocal: Bool
        public let detail: String
    }

    /// A button: its title and what it does. `isProminent` marks the one
    /// that settles the usual case.
    public struct Choice: Sendable, Equatable, Identifiable {
        public let id: Int
        public let title: String
        public let action: DeviceSyncAttentionAction
        public let isProminent: Bool
    }

    public let item: DeviceSyncAttentionItem
    public let title: String
    /// What happened, naming the devices.
    public let problem: String
    public let devices: [String]
    /// "This Mac: Remaining / Studio: Used", one per other device.
    public let values: [String]
    public let versions: [Version]
    /// "Sections both changed: Setup, Tests", for AGENTS.md.
    public let sections: String?
    public let choices: [Choice]
    public let place: Place

    public var id: String { item.id }

    public init(_ item: DeviceSyncAttentionItem, names: [String: String]) {
        self.item = item
        title = item.objectName
        let name: (String) -> String = { id in
            names[id] ?? L10n.Settings.DeviceSync.unnamedDevice(id: String(id.prefix(4)).uppercased())
        }
        devices = item.deviceIDs.map(name)
        let list = Self.list(devices)
        switch item.problem {
        case .newSkill: problem = L10n.Settings.DeviceSync.Attention.Problem.newSkill(devices: list)
        case .conflict:
            if item.unrelatedDeviceIDs.isEmpty {
                problem = L10n.Settings.DeviceSync.Attention.Problem.conflict(devices: list)
            } else if Set(item.deviceIDs).isSubset(of: item.unrelatedDeviceIDs) {
                problem = L10n.Settings.DeviceSync.Attention.Problem.neverMatched(devices: list)
            } else {
                problem = L10n.Settings.DeviceSync.Attention.Problem.differentCopies(devices: list)
            }
        case .removed: problem = L10n.Settings.DeviceSync.Attention.Problem.removed(devices: list)
        case .updateAvailable: problem = L10n.Settings.DeviceSync.Attention.Problem.update(devices: list)
        case let .itemError(error): problem = error.message
        case let .rangeError(failure): problem = failure.backgroundMessage
        }

        values = item.candidates.compactMap { candidate in
            guard let setting = candidate.setting else { return nil }
            return L10n.Settings.DeviceSync.Attention.values(
                local: setting.local.map(Self.label) ?? L10n.Settings.DeviceSync.Attention.notSet,
                device: name(candidate.selection.deviceID), remote: Self.label(setting.remote))
        }

        var versions: [Version] = []
        // Skills and AGENTS.md: each side's last change and, for another
        // device's version, which files differ. Settings say their values.
        if case let .library(id) = item.destination, id.scope != .settings,
           [.conflict, .updateAvailable, .newSkill].contains(item.problem) {
            if item.problem != .newSkill, let modified = item.localModifiedAt {
                versions.append(Version(id: "local", device: L10n.Settings.DeviceSync.thisMac, isLocal: true,
                                        detail: Self.detail(modified: modified, files: nil)))
            }
            for candidate in item.candidates {
                let detail = Self.detail(modified: candidate.modifiedAt, files: candidate.files?.summary)
                guard !detail.isEmpty else { continue }
                versions.append(Version(id: candidate.selection.deviceID + "/" + candidate.selection.hash,
                                        device: name(candidate.selection.deviceID), isLocal: false, detail: detail))
            }
        }
        self.versions = versions

        var titles: [String] = []
        for conflict in item.candidates.flatMap(\.sections) {
            let title = conflict.title.map { DeviceSyncRemoteText.plain($0, limit: 160) }
                ?? L10n.Settings.DeviceSync.Library.Instructions.untitled
            if !titles.contains(title) { titles.append(title) }
        }
        if titles.isEmpty {
            sections = nil
        } else {
            let list = Self.list(titles)
            sections = item.unrelatedDeviceIDs.isEmpty
                ? L10n.Settings.DeviceSync.Attention.sections(titles: list)
                : L10n.Settings.DeviceSync.Attention.differentSections(titles: list)
        }

        let byDevice = Set(item.candidates.map(\.selection.deviceID)).count > 1
        let conflict = item.problem == .conflict
        choices = item.actions.enumerated().compactMap { index, action in
            guard let title = Self.title(action, deviceName: byDevice ? name : nil) else { return nil }
            return Choice(id: index, title: title, action: action, isProminent: index == 0 && !conflict)
        }

        switch item.destination {
        case let .range(range): place = .range(range)
        case let .library(.skill(name)): place = .skill(name)
        case .library(.instructions): place = .instructions
        case let .library(.setting(key)): place = .setting(key)
        }
    }

    /// The library item the row's choices act on, if it has one.
    public var libraryItem: DeviceSyncLibraryItemID? {
        if case let .library(id) = item.destination { return id }
        return nil
    }

    private static func title(_ action: DeviceSyncAttentionAction, deviceName: ((String) -> String)?) -> String? {
        func from(_ choice: String, _ selection: DeviceSyncLibrarySelection) -> String {
            guard let deviceName else { return choice }
            return L10n.Settings.DeviceSync.Attention.choiceFrom(choice: choice, device: deviceName(selection.deviceID))
        }
        switch action {
        case .retrySync: return L10n.Settings.Remote.syncNow
        case let .reviewInstructions(selection, _):
            return from(L10n.Settings.DeviceSync.Library.Instructions.resolve, selection)
        case let .library(library):
            switch library {
            case let .confirmInstall(selection): return from(DeviceSyncLibraryChoice.install.title, selection)
            case let .adopt(selection, _): return from(DeviceSyncLibraryChoice.useTheirs.title, selection)
            case let .keepBoth(selection): return from(DeviceSyncLibraryChoice.keepBoth.title, selection)
            case .keepLocal: return DeviceSyncLibraryChoice.keepMine.title
            case .deferInstall: return DeviceSyncLibraryChoice.notNow.title
            case .removeLocal: return DeviceSyncLibraryChoice.removeLocal.title
            case .acknowledgeRemoval: return DeviceSyncLibraryChoice.keepLocalCopy.title
            case let .excludeSkill(_, excluded):
                return excluded ? DeviceSyncLibraryChoice.stopSyncing.title : DeviceSyncLibraryChoice.startSyncing.title
            case .resolveInstructions, .undo, .preferences: return nil
            }
        }
    }

    private static func detail(modified: Date?, files: String?) -> String {
        var parts: [String] = []
        if let modified {
            parts.append(L10n.Settings.DeviceSync.Library.modifiedAt(
                when: AppLocale.string(modified, dateStyle: .medium, timeStyle: .short)))
        }
        if let files { parts.append(files) }
        return parts.joined(separator: " · ")
    }

    static func label(_ value: DeviceSyncLibrarySettingValue) -> String {
        switch value {
        case let .language(language): language.displayName
        case let .displayMode(mode): mode.label
        case let .popoverDensity(density): density.label
        case let .menuBarColorBasis(basis): basis.label
        case let .toggle(on): on ? L10n.Common.on : L10n.Common.off
        }
    }

    /// "Studio and Office Mac", in the app's language.
    static func list(_ parts: [String]) -> String {
        let formatter = ListFormatter()
        formatter.locale = AppLocale.current
        return formatter.string(from: parts) ?? parts.joined(separator: ", ")
    }
}

public extension DeviceSyncLibraryFileDiff {
    /// Describes the peer's files relative to this Mac.
    var summary: String? {
        var parts: [String] = []
        if !modified.isEmpty { parts.append(L10n.Settings.DeviceSync.Library.Files.different(count: modified.count)) }
        if !added.isEmpty { parts.append(L10n.Settings.DeviceSync.Library.Files.notOnThisMac(count: added.count)) }
        if !removed.isEmpty { parts.append(L10n.Settings.DeviceSync.Library.Files.onlyOnThisMac(count: removed.count)) }
        guard !parts.isEmpty else { return nil }
        return L10n.Settings.DeviceSync.Library.Files.relativeToThisMac(
            summary: parts.joined(separator: L10n.Settings.DeviceSync.Library.Files.separator))
    }
}

public extension DeviceSyncLibraryNotice {
    /// Why an item stays on this Mac, when the general "not synced"
    /// sentence does not say it.
    var explanation: String? {
        switch self {
        case let .symbolicLink(path): L10n.Settings.DeviceSync.Library.Notice.symbolicLink(path: DeviceSyncRemoteText.plain(path, limit: 200))
        case .linkedSource, .managedSource: nil
        }
    }
}

public extension DeviceSyncLibraryError {
    /// What happened and what to do.
    var message: String {
        switch self {
        case .changed: L10n.Settings.DeviceSync.Library.Error.changed
        case .busy: L10n.Settings.DeviceSync.Library.Error.busy
        case .tooLarge: L10n.Settings.DeviceSync.Library.Error.tooLarge
        case .invalidContent: L10n.Settings.DeviceSync.Library.Error.invalid
        case .confirmationRequired: L10n.Settings.DeviceSync.Library.Error.confirm
        case .conflict: L10n.Settings.DeviceSync.Library.Error.conflict
        case .unavailable: L10n.Settings.DeviceSync.Library.Error.unavailable
        }
    }
}
