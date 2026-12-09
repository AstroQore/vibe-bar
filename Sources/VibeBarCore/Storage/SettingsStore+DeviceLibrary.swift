import CoreFoundation
import Foundation

/// Shares SettingsStore's raw document and advisory lock. The last local
/// value observed by sync is the compare-and-swap baseline for one key.
struct SyncLibrarySettings: Sendable {
    let homeDirectory: String

    private var file: URL {
        VibeBarLocalStore.baseDirectory(homeDirectory: homeDirectory).appendingPathComponent("settings.json")
    }

    func read() throws -> [DeviceSyncLibrarySetting: Data] {
        let object = try document()
        return DeviceSyncLibrarySetting.allCases.reduce(into: [:]) { $0[$1] = Self.value($1, in: object) }
    }

    func skillInstallDefaults() throws -> (apps: [SkillAppTarget], method: SkillSyncMethod) {
        let object = try document()
        let names = object["skillsDefaultApps"] as? [String] ?? []
        let apps = names.compactMap(SkillAppTarget.init(rawValue:)).filter(\.supportsProjection)
        let method = (object["skillsSyncMethod"] as? String).flatMap(SkillSyncMethod.init(rawValue:)) ?? .auto
        return (apps, method)
    }

    func apply(_ key: DeviceSyncLibrarySetting, content: Data, expected: String?) throws {
        let raw = String(decoding: content, as: UTF8.self)
        guard let value = key.documentValue(raw) else { throw DeviceSyncLibraryError.invalidContent }
        let directory = file.deletingLastPathComponent()
        try SkillFileSystem.validateExistingDirectoryAncestors(directory.appendingPathComponent("run/settings.lock"),
                                                              homeDirectory: homeDirectory)
        try SharedFileLock.withRequiredLock(named: "settings", in: directory) {
            var document = try document()
            let current = Self.value(key, in: document)
            if current == content { return }
            guard let current, SyncLibraryArchive.digest(current) == expected else { throw DeviceSyncLibraryError.changed }
            document[key.rawValue] = value
            try VibeBarLocalStore.writeData(SettingsDocument.data(from: document), to: file, base: directory)
        }
    }

    private func document() throws -> SettingsDocument.Object {
        try SkillFileSystem.validateExistingDirectoryAncestors(file, homeDirectory: homeDirectory)
        switch SkillFileSystem.presence(of: file) {
        case .absent: return [:]
        case .present(.regularFile):
            guard let size = try FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int,
                  size <= SettingsDocument.maximumBytes,
                  let object = SettingsDocument.read(from: file) else { throw DeviceSyncLibraryError.unavailable }
            return object
        default: throw DeviceSyncLibraryError.unavailable
        }
    }

    private static func value(_ key: DeviceSyncLibrarySetting, in object: SettingsDocument.Object) -> Data? {
        let raw: String
        if let value = object[key.rawValue] {
            if key.isBoolean {
                guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
                raw = number.boolValue ? "true" : "false"
            } else {
                guard let text = value as? String else { return nil }
                raw = text
            }
        } else {
            let defaults = AppSettings.default
            switch key {
            case .menuBarColorBasis: raw = defaults.menuBarColorBasis.rawValue
            case .language: raw = defaults.language.rawValue
            case .displayMode: raw = defaults.displayMode.rawValue
            case .popoverDensity: raw = defaults.popoverDensity.rawValue
            case .menuBarTextEnabled: raw = defaults.menuBarTextEnabled ? "true" : "false"
            case .skillsShowBuiltIn: raw = defaults.skillsShowBuiltIn ? "true" : "false"
            }
        }
        guard key.documentValue(raw) != nil else { return nil }
        return Data(raw.utf8)
    }
}

extension DeviceSyncLibrarySetting {
    var isBoolean: Bool { self == .menuBarTextEnabled || self == .skillsShowBuiltIn }

    func libraryValue(_ data: Data) -> DeviceSyncLibrarySettingValue? {
        let raw = String(decoding: data, as: UTF8.self)
        switch self {
        case .menuBarColorBasis: return MenuBarColorBasis(rawValue: raw).map(DeviceSyncLibrarySettingValue.menuBarColorBasis)
        case .language: return AppLanguage(rawValue: raw).map(DeviceSyncLibrarySettingValue.language)
        case .displayMode: return DisplayMode(rawValue: raw).map(DeviceSyncLibrarySettingValue.displayMode)
        case .popoverDensity: return PopoverDensity(rawValue: raw).map(DeviceSyncLibrarySettingValue.popoverDensity)
        case .menuBarTextEnabled, .skillsShowBuiltIn:
            if raw == "true" { return .toggle(true) }
            if raw == "false" { return .toggle(false) }
            return nil
        }
    }

    func documentValue(_ raw: String) -> Any? {
        switch libraryValue(Data(raw.utf8)) {
        case let .menuBarColorBasis(value): value.rawValue
        case let .language(value): value.rawValue
        case let .displayMode(value): value.rawValue
        case let .popoverDensity(value): value.rawValue
        case let .toggle(value): value
        case nil: nil
        }
    }
}
