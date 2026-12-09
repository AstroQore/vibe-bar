import Foundation

extension SkillsService {
    func removeLibrarySkill(_ name: String, expected: String) async throws {
        try SyncLibraryArchive.validateName(name)
        let registry = await store.snapshot().skills.filter { $0.directory == name }
        guard !tidyMutationInProgress, registry.count <= 1, registry.first?.isLinked != true,
              registry.first?.companion == nil, !CompanionSkillCatalog.directoryNames.contains(name),
              try engine.libraryArchive(name).map({ SyncLibraryArchive.digest($0.data) }) == expected else {
            throw DeviceSyncLibraryError.changed
        }
        do {
            try SkillFileSystem.validateExistingDirectoryAncestors(
                backups.rootDirectory.appendingPathComponent(name), homeDirectory: homeDirectory)
            for app in SkillAppTarget.allCases where app.supportsProjection {
                try SkillFileSystem.validateExistingDirectoryAncestors(
                    engine.destination(for: name, app: app), homeDirectory: homeDirectory)
            }
        } catch {
            throw DeviceSyncLibraryError.unavailable
        }
        try Task.checkCancellation()
        _ = try await uninstall(registry.first ?? makeLocalSkill(directoryName: name))
    }

    struct LibraryInventory {
        var contents: [String: SyncLibraryValue] = [:]
        var notices: [String: DeviceSyncLibraryNotice] = [:]
        var blocked: [String: DeviceSyncLibraryError] = [:]
    }

    func libraryInventory(excluding excluded: Set<String>) async throws -> LibraryInventory {
        let registry = await store.snapshot().skills
        let shared = SkillAppCatalog.ssotDirectory(homeDirectory: homeDirectory)
        try SkillFileSystem.validateExistingDirectoryAncestors(shared, homeDirectory: homeDirectory)
        let names: [String]
        switch SkillFileSystem.presence(of: shared) {
        case .absent: names = []
        case .present(.directory): names = try FileManager.default.contentsOfDirectory(atPath: shared.path)
        case .present, .unreadable: throw DeviceSyncLibraryError.unavailable
        }
        let linked = Set(registry.filter(\.isLinked).map(\.directory))
        let protected = Set(registry.filter { $0.companion != nil }.map(\.directory))
            .union(CompanionSkillCatalog.directoryNames)
        var result = LibraryInventory()
        var cache: [String: (stamp: Data, value: SyncLibraryValue)] = [:]
        for name in names where SkillPathValidator.isValid(name) && !excluded.contains(name) {
            try Task.checkCancellation()
            if linked.contains(name) {
                result.notices[name] = .linkedSource
                continue
            }
            guard !protected.contains(name) else {
                result.notices[name] = .managedSource
                continue
            }
            do {
                let existing = libraryArchiveCache[name]
                guard let (stamp, data, modifiedAt) = try engine.libraryArchive(name, cached: existing.map({ ($0.stamp, $0.value.content) })) else {
                    continue
                }
                var value = existing.flatMap { $0.stamp == stamp ? $0.value : nil } ?? SyncLibraryValue(data)
                value.modifiedAt = modifiedAt
                cache[name] = (stamp, value)
                result.contents[name] = value
            } catch is CancellationError {
                throw CancellationError()
            } catch let notice as DeviceSyncLibraryNotice {
                result.notices[name] = notice
            } catch {
                result.blocked[name] = error as? DeviceSyncLibraryError ?? .unavailable
            }
        }
        libraryArchiveCache = cache
        return result
    }

    func prepareLibrarySkillBackup(_ name: String, expected: String) async throws -> URL {
        try SyncLibraryArchive.validateName(name)
        let registry = await store.snapshot().skills.filter { $0.directory == name }
        guard registry.count <= 1, registry.first?.isLinked != true, registry.first?.companion == nil,
              !CompanionSkillCatalog.directoryNames.contains(name),
              try engine.libraryArchive(name).map({ SyncLibraryArchive.digest($0.data) }) == expected else {
            throw DeviceSyncLibraryError.changed
        }
        let skill = try registry.first ?? makeLocalSkill(directoryName: name)
        return try backups.createBackup(of: name, skill: skill)
    }

    func applyLibrarySkill(_ name: String, content: Data, expected: String?, defaultApps: [SkillAppTarget],
                           syncMethod: SkillSyncMethod, preparedBackup: URL? = nil,
                           operation: UUID = UUID()) async throws -> URL? {
        try SyncLibraryArchive.validateName(name)
        let entries = SyncLibraryArchive.portableEntries(try SyncLibraryArchive.decode(content))
        let sharedContent = try SyncLibraryArchive.encode(entries)
        guard !CompanionSkillCatalog.directoryNames.contains(name) else { throw DeviceSyncLibraryError.unavailable }
        let registry = await store.snapshot().skills.filter { $0.directory == name }
        guard !tidyMutationInProgress, registry.count <= 1, registry.first?.isLinked != true,
              registry.first?.companion == nil else { throw DeviceSyncLibraryError.unavailable }
        let desired = SyncLibraryArchive.digest(sharedContent)
        let currentArchive = try engine.libraryArchive(name)?.data
        let current = currentArchive.map(SyncLibraryArchive.digest)
        guard current == expected || current == desired else { throw DeviceSyncLibraryError.changed }
        try engine.clearLibraryStage(operation)
        var skill = try registry.first ?? (current == nil ? Skill(
            id: .local(directory: name), name: name, description: nil, directory: name,
            installedAt: Date(), contentHash: nil
        ) : makeLocalSkill(directoryName: name))
        let existing = registry.first != nil
        let projections = existing ? Array(skill.apps.keys) : defaultApps
        var copied: [SkillAppTarget: Data] = [:]
        for app in projections where app.supportsProjection {
            let destination = engine.destination(for: name, app: app)
            try SkillFileSystem.validateExistingDirectoryAncestors(destination.deletingLastPathComponent().appendingPathComponent(name), homeDirectory: homeDirectory)
            switch SkillFileSystem.kind(of: destination) {
            case .missing: break
            case .symlink:
                guard SkillFileSystem.lexicalSymlinkTarget(of: destination)?.path == engine.sourceDirectory(for: name).path else {
                    throw DeviceSyncLibraryError.changed
                }
            case .directory:
                let archive = try engine.libraryArchive(at: destination)
                guard archive == sharedContent || SyncLibraryArchive.digest(archive) == expected else { throw DeviceSyncLibraryError.changed }
                copied[app] = archive
            default: throw DeviceSyncLibraryError.changed
            }
        }
        let backup: URL?
        if let current, current != desired {
            if let preparedBackup {
                guard try SyncLibraryArchive.digest(libraryBackupContent(preparedBackup, name: name)) == current else {
                    throw DeviceSyncLibraryError.changed
                }
                backup = preparedBackup
            } else {
                backup = try backups.createBackup(of: name, skill: skill)
            }
        } else { backup = nil }
        if current != desired {
            for (app, archive) in copied where archive != sharedContent {
                _ = try backups.createBackup(ofCopy: engine.destination(for: name, app: app), app: app, skill: skill)
            }
            guard try engine.libraryArchive(name).map({ SyncLibraryArchive.digest($0.data) }) == current else {
                throw DeviceSyncLibraryError.changed
            }
            try engine.writeLibraryArchive(entries, at: engine.sourceDirectory(for: name), replacing: current != nil,
                                           expected: currentArchive, operation: operation)
        }
        let installed = try makeLocalSkill(directoryName: name)
        skill.name = installed.name
        skill.description = installed.description
        skill.contentHash = installed.contentHash
        skill.updatedAt = Date()
        for app in projections where app.supportsProjection {
            let target = engine.destination(for: name, app: app)
            if SkillFileSystem.kind(of: target) == .symlink {
                guard SkillFileSystem.lexicalSymlinkTarget(of: target)?.path == engine.sourceDirectory(for: name).path else {
                    throw DeviceSyncLibraryError.changed
                }
                if skill.apps[app] == nil { skill.apps[app] = .init(method: .symlink, adopted: true) }
                continue
            }
            if SkillFileSystem.kind(of: target) == .directory {
                let archive = try engine.libraryArchive(at: target)
                if archive == sharedContent {
                    skill.apps[app] = .init(method: .copy, contentHashAtCopy: installed.contentHash)
                    continue
                }
                guard archive == copied[app] else { throw DeviceSyncLibraryError.changed }
                try engine.writeLibraryArchive(entries, at: target, replacing: true, expected: archive, operation: operation)
                skill.apps[app] = .init(method: .copy, contentHashAtCopy: installed.contentHash)
                continue
            }
            let method = skill.apps[app]?.method == .copy ? SkillSyncMethod.copy : syncMethod
            skill.apps[app] = try engine.materialize(skillDirectoryName: name, into: app, method: method, recorded: skill.apps[app])
        }
        try await store.upsert(skill)
        libraryArchiveCache[name] = nil
        return backup
    }

    func undoLibraryInstall(_ name: String, expected: String) async throws {
        let registry = await store.snapshot().skills
        let current = try engine.libraryArchive(name).map { SyncLibraryArchive.digest($0.data) }
        guard current != nil else {
            if let skill = registry.first(where: { $0.directory == name && !$0.isLinked && $0.companion == nil }) {
                _ = try await uninstall(skill.id)
            }
            return
        }
        guard current == expected, let skill = registry.first(where: { $0.directory == name && !$0.isLinked && $0.companion == nil }) else {
            throw DeviceSyncLibraryError.changed
        }
        _ = try await uninstall(skill.id)
    }

    func libraryBackupContent(_ location: URL, name: String) throws -> Data {
        let root = backups.rootDirectory
        guard location.deletingLastPathComponent() == root,
              backups.listBackups().contains(where: { $0.url == location && $0.skill?.directory == name }) else {
            throw DeviceSyncLibraryError.unavailable
        }
        let backup = location.appendingPathComponent("skill", isDirectory: true)
        return try engine.libraryArchive(at: backup)
    }
}
