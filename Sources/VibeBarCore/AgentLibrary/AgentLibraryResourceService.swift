import Foundation

/// Ownership of one subagent or command file. `fingerprint` is the SHA-256
/// of the exact bytes the Library wrote, or of the user's file when it was
/// handed over with Adopt; only a file still equal to it may be rewritten or
/// removed.
struct AgentResourceReceipt: Codable {
    let kind: AgentResourceKind
    let target: AgentLibraryTarget
    let name: String
    let fingerprint: String
    let adopted: Bool
    static func key(_ kind: AgentResourceKind, _ target: AgentLibraryTarget, _ name: String) -> String {
        kind.rawValue + "|" + target.rawValue + "|" + name
    }
}

struct AgentResourceStore: Codable {
    var definitions: [AgentResourceDefinition]
}

extension AgentLibraryService {
    static let resourceStorePath = "resources.json"
    static let resourceReceiptPath = "resource_projections.json"

    /// Reads every verified folder once, without writing, executing or
    /// following links. Meant to run off the main thread; the result is
    /// everything the page draws.
    public func resourceInventory() -> AgentResourceInventory {
        var definitions: [AgentResourceDefinition] = []
        var storeRevision = "unavailable"
        var storeStatus = AgentLibraryFileStatus.ready
        var storeError: String?
        do {
            let loaded = try resourceStore()
            definitions = loaded.store.definitions; storeRevision = loaded.revision
            if loaded.revision == "missing" { storeStatus = .missing }
        } catch { storeStatus = Self.status(error); storeError = Self.code(error) }
        let receipts = (try? resourceReceipts()) ?? [:]
        var directories: [AgentResourceDirectorySummary] = []
        var found: [String: AgentResourceFile] = [:]
        for kind in AgentResourceKind.allCases {
            for target in AgentLibraryTarget.allCases {
                let writable = kind.location(target)
                guard let location = writable ?? kind.readOnlyLocation(target) else { continue }
                let path = files.home.appendingPathComponent(location.directory).path
                do {
                    guard let names = try files.listDirectory(location.directory) else {
                        directories.append(.init(kind: kind, target: target, path: path, status: .missing, errorCode: nil,
                                                 isReadOnly: writable == nil, fileCount: 0))
                        continue
                    }
                    let suffix = "." + location.fileExtension
                    var count = 0
                    for leaf in names where leaf.hasSuffix(suffix) && leaf.count > suffix.count {
                        let file = resourceFile(kind: kind, target: target, name: String(leaf.dropLast(suffix.count)),
                                                location: location, readOnly: writable == nil, receipts: receipts)
                        found[file.id] = file
                        count += 1
                    }
                    directories.append(.init(kind: kind, target: target, path: path, status: writable == nil ? .unsupported : .ready,
                                             errorCode: writable == nil ? AgentLibraryError.unsupportedTarget.code : nil,
                                             isReadOnly: writable == nil, fileCount: count))
                } catch {
                    directories.append(.init(kind: kind, target: target, path: path, status: Self.status(error),
                                             errorCode: Self.code(error), isReadOnly: writable == nil, fileCount: 0))
                }
            }
        }
        let folders = Dictionary(uniqueKeysWithValues: directories.map { ($0.id, $0) })
        let groups = definitions.map { definition -> AgentResourceGroup in
            var groupFiles: [AgentLibraryTarget: AgentResourceFile] = [:]
            var states: [AgentLibraryTarget: AgentLibraryShareState] = [:]
            var omitted: [AgentLibraryTarget: [String]] = [:]
            let valid = (try? AgentResourceFormatter.validate(definition)) != nil
            for target in definition.kind.targets {
                let conversion = AgentResourceFormatter.conversion(definition, to: target)
                if case .success(let fields) = conversion { omitted[target] = fields }
                let key = AgentResourceReceipt.key(definition.kind, target, definition.name)
                let folder = folders[definition.kind.rawValue + "|" + target.rawValue]
                if let file = found.removeValue(forKey: key) {
                    groupFiles[target] = file
                    if file.status == .ready, let parsed = file.parsed,
                       AgentResourceFormatter.equivalent(parsed, definition, in: target) {
                        states[target] = .shared(managed: file.managed)
                    } else if file.status == .ready || file.status == .invalid {
                        states[target] = .differs
                    } else {
                        states[target] = .unavailable(code: file.errorCode ?? AgentLibraryError.ioFailure.code)
                    }
                } else if let folder, folder.status != .ready && folder.status != .missing {
                    states[target] = .unavailable(code: folder.errorCode ?? AgentLibraryError.ioFailure.code)
                } else if case .failure(let error) = conversion {
                    states[target] = .unavailable(code: error.code)
                } else if !valid {
                    states[target] = .unavailable(code: AgentLibraryError.invalidDefinition.code)
                } else {
                    states[target] = .off
                }
            }
            return .init(definition: definition, files: groupFiles, states: states, omittedFields: omitted)
        }
        let unmanaged = found.values.sorted {
            ($0.kind.rawValue, $0.target.rawValue, $0.name) < ($1.kind.rawValue, $1.target.rawValue, $1.name)
        }
        return .init(storeRevision: storeRevision, storeStatus: storeStatus, storeErrorCode: storeError,
                     groups: groups, unmanaged: unmanaged, directories: directories)
    }

    /// Saves a definition. An edit also rewrites every copy the Library still
    /// owns; copies the user changed are reported, never overwritten.
    public func saveResource(_ input: AgentResourceDefinition, expectedStoreRevision: String,
                             isNew: Bool) throws -> AgentLibraryMutationResult {
        var definition = input
        definition.body = AgentResourceFormatter.normalizedBody(definition.body)
        definition.description = definition.description.trimmingCharacters(in: .whitespacesAndNewlines)
        var store = try resourceStore(expectedRevision: expectedStoreRevision).store
        if let index = store.definitions.firstIndex(where: { $0.id == definition.id }) {
            guard !isNew else { throw AgentLibraryError.sameNameConflict }
            // Native fields come only from an adopted file and are not edited.
            definition.nativeFields = store.definitions[index].nativeFields
            definition.nativeTarget = store.definitions[index].nativeTarget
            try AgentResourceFormatter.validate(definition)
            if store.definitions[index] == definition { return .init() }
            store.definitions[index] = definition
        } else {
            guard isNew else { throw AgentLibraryError.notFound }
            definition.nativeFields = []; definition.nativeTarget = nil
            try AgentResourceFormatter.validate(definition)
            store.definitions.append(definition)
        }
        let revision = try saveResourceStore(store, expectedRevision: expectedStoreRevision)
        let owned = try resourceReceipts().values.filter { $0.kind == definition.kind && $0.name == definition.name }
        var targets: [AgentLibraryTarget: String] = [:]
        for receipt in owned {
            guard let relative = definition.kind.location(receipt.target)?.relativePath(definition.name),
                  let snapshot = try? files.snapshot(relative) else { continue }
            targets[receipt.target] = snapshot.revision
        }
        return targets.isEmpty ? .init() : try shareResource(id: definition.id, storeRevision: revision, targets: targets)
    }

    /// Writes the definition into each selected agent whose file revision is
    /// still the one the caller saw. A missing file is created; a file the
    /// Library owns is updated; anything else is the user's and is refused.
    public func shareResource(id: String, storeRevision: String,
                              targets: [AgentLibraryTarget: String]) throws -> AgentLibraryMutationResult {
        let store = try resourceStore(expectedRevision: storeRevision).store
        guard let definition = store.definitions.first(where: { $0.id == id }) else { throw AgentLibraryError.notFound }
        var result = AgentLibraryMutationResult()
        for target in AgentLibraryTarget.allCases where targets[target] != nil {
            do {
                let data = try AgentResourceFormatter.render(definition, for: target)
                guard let relative = definition.kind.location(target)?.relativePath(definition.name) else {
                    throw AgentLibraryError.unsupportedTarget
                }
                // The definition must not change under a multi-target share.
                _ = try resourceStore(expectedRevision: storeRevision)
                let before = try files.guarded(relative, revision: targets[target]!)
                let key = AgentResourceReceipt.key(definition.kind, target, definition.name)
                var receipts = try resourceReceipts()
                if let current = before.data {
                    if let parsed = try? AgentResourceFormatter.parse(current, kind: definition.kind, target: target,
                                                                     name: definition.name),
                       AgentResourceFormatter.equivalent(parsed, definition, in: target) {
                        // An equal file is reused; it is not claimed.
                        result.unchanged.append(target)
                        continue
                    }
                    guard let receipt = receipts[key] else { throw AgentLibraryError.sameNameConflict }
                    guard receipt.fingerprint == AgentLibraryFiles.digest(current) else {
                        throw AgentLibraryError.projectionModified
                    }
                }
                let backup = try files.write(relative, data: data, expectedRevision: targets[target]!)
                result.changed.append(target); result.backups.append(backup)
                // Ownership is published only after the write, from fresh receipts.
                receipts = try resourceReceipts()
                receipts[key] = .init(kind: definition.kind, target: target, name: definition.name,
                                      fingerprint: AgentLibraryFiles.digest(data), adopted: receipts[key]?.adopted ?? false)
                try saveResourceReceipts(receipts)
            } catch { result.problems.append(.init(target: target, code: Self.code(error))) }
        }
        return result
    }

    /// Removes a copy the Library owns, after a backup. The permission is
    /// withdrawn first, so a failed deletion leaves the file to the user.
    public func withdrawResource(id: String, target: AgentLibraryTarget,
                                 expectedRevision: String) throws -> AgentLibraryMutationResult {
        let (kind, name) = try Self.resourceID(id)
        guard let relative = kind.location(target)?.relativePath(name) else { throw AgentLibraryError.unsupportedTarget }
        var receipts = try resourceReceipts()
        let key = AgentResourceReceipt.key(kind, target, name)
        guard let receipt = receipts[key] else { throw AgentLibraryError.notOwnedProjection }
        let before = try files.guarded(relative, revision: expectedRevision)
        guard let data = before.data else {
            receipts.removeValue(forKey: key); try saveResourceReceipts(receipts)
            return .init(unchanged: [target])
        }
        guard AgentLibraryFiles.digest(data) == receipt.fingerprint else { throw AgentLibraryError.projectionModified }
        receipts.removeValue(forKey: key)
        try saveResourceReceipts(receipts)
        let backup = try files.remove(relative, expectedRevision: expectedRevision)
        return .init(changed: [target], backups: [backup])
    }

    /// Records an agent's own file as a Library definition and hands that
    /// file to the Library. Nothing in the agent's folder is written.
    public func adoptResource(kind: AgentResourceKind, target: AgentLibraryTarget, name: String,
                              expectedRevision: String, storeRevision: String) throws -> AgentLibraryMutationResult {
        guard let relative = kind.location(target)?.relativePath(name) else { throw AgentLibraryError.unsupportedTarget }
        let snapshot = try files.guarded(relative, revision: expectedRevision)
        guard let data = snapshot.data else { throw AgentLibraryError.notFound }
        let parsed = try AgentResourceFormatter.parse(data, kind: kind, target: target, name: name)
        try AgentResourceFormatter.validate(parsed)
        var store = try resourceStore(expectedRevision: storeRevision).store
        if let existing = store.definitions.first(where: { $0.id == parsed.id }) {
            guard AgentResourceFormatter.equivalent(parsed, existing, in: target) else { throw AgentLibraryError.sameNameConflict }
        } else {
            store.definitions.append(parsed)
            _ = try saveResourceStore(store, expectedRevision: storeRevision)
        }
        var receipts = try resourceReceipts()
        _ = try files.guarded(relative, revision: expectedRevision)
        receipts[AgentResourceReceipt.key(kind, target, name)] = .init(kind: kind, target: target, name: name,
            fingerprint: AgentLibraryFiles.digest(data), adopted: true)
        try saveResourceReceipts(receipts)
        return .init(unchanged: [target])
    }

    /// Deletes a definition: copies the Library still owns are removed after
    /// a backup; copies the user changed lose their receipt and stay.
    public func deleteResource(id: String, storeRevision: String) throws -> AgentLibraryMutationResult {
        var store = try resourceStore(expectedRevision: storeRevision).store
        guard let index = store.definitions.firstIndex(where: { $0.id == id }) else { throw AgentLibraryError.notFound }
        let definition = store.definitions[index]
        var result = AgentLibraryMutationResult()
        for target in definition.kind.targets {
            let key = AgentResourceReceipt.key(definition.kind, target, definition.name)
            do {
                var receipts = try resourceReceipts()
                guard let receipt = receipts.removeValue(forKey: key) else { continue }
                let relative = definition.kind.location(target)!.relativePath(definition.name)
                let snapshot = try files.snapshot(relative)
                try saveResourceReceipts(receipts)
                if let data = snapshot.data, AgentLibraryFiles.digest(data) == receipt.fingerprint {
                    result.backups.append(try files.remove(relative, expectedRevision: snapshot.revision))
                    result.changed.append(target)
                } else {
                    result.unchanged.append(target)
                }
            } catch { result.problems.append(.init(target: target, code: Self.code(error))) }
        }
        store.definitions.remove(at: index)
        _ = try saveResourceStore(store, expectedRevision: storeRevision)
        return result
    }

    func resourceFile(kind: AgentResourceKind, target: AgentLibraryTarget, name: String, location: AgentResourceLocation,
                      readOnly: Bool, receipts: [String: AgentResourceReceipt]) -> AgentResourceFile {
        let relative = location.relativePath(name)
        let path = files.home.appendingPathComponent(relative).path
        func failed(_ status: AgentLibraryFileStatus, _ code: String) -> AgentResourceFile {
            .init(kind: kind, target: target, name: name, path: path, revision: "unavailable", status: status,
                  errorCode: code, parsed: nil, managed: false, isReadOnly: readOnly)
        }
        guard AgentResourceFormatter.validName(name) else { return failed(.invalid, AgentLibraryError.invalidDefinition.code) }
        do {
            let data: Data
            let revision: String
            if readOnly {
                guard let read = try files.readOnly(relative, limit: AgentLibraryFiles.maximumResourceBytes).data else {
                    throw AgentLibraryError.notFound
                }
                data = read; revision = AgentLibraryFiles.digest(read)
            } else {
                let snapshot = try files.snapshot(relative)
                guard let read = snapshot.data else { throw AgentLibraryError.notFound }
                data = read; revision = snapshot.revision
            }
            var parsed: AgentResourceDefinition?
            var code: String? = readOnly ? AgentLibraryError.unsupportedTarget.code : nil
            do { parsed = try AgentResourceFormatter.parse(data, kind: kind, target: target, name: name) }
            catch { code = Self.code(error) }
            let receipt = receipts[AgentResourceReceipt.key(kind, target, name)]
            return .init(kind: kind, target: target, name: name, path: path, revision: revision,
                         status: parsed == nil ? .invalid : (readOnly ? .unsupported : .ready), errorCode: code,
                         parsed: parsed, managed: !readOnly && receipt?.fingerprint == AgentLibraryFiles.digest(data),
                         isReadOnly: readOnly)
        } catch { return failed(Self.status(error), Self.code(error)) }
    }

    static func resourceID(_ id: String) throws -> (AgentResourceKind, String) {
        guard let colon = id.firstIndex(of: ":"), let kind = AgentResourceKind(rawValue: String(id[..<colon])) else {
            throw AgentLibraryError.notFound
        }
        let name = String(id[id.index(after: colon)...])
        guard AgentResourceFormatter.validName(name) else { throw AgentLibraryError.notFound }
        return (kind, name)
    }

    func resourceStore(expectedRevision: String? = nil) throws -> (store: AgentResourceStore, revision: String) {
        let stored = try files.readStorage(Self.resourceStorePath)
        let revision = stored.map(AgentLibraryFiles.digest) ?? "missing"
        if let expectedRevision, expectedRevision != revision { throw AgentLibraryError.staleRevision }
        guard let stored else { return (.init(definitions: []), revision) }
        guard let store = try? JSONDecoder().decode(AgentResourceStore.self, from: stored),
              Set(store.definitions.map(\.id)).count == store.definitions.count,
              store.definitions.allSatisfy({ (try? AgentResourceFormatter.validate($0)) != nil }) else {
            throw AgentLibraryError.invalidDocument
        }
        return (store, revision)
    }
    func saveResourceStore(_ store: AgentResourceStore, expectedRevision: String) throws -> String {
        let current = try files.readStorage(Self.resourceStorePath).map(AgentLibraryFiles.digest) ?? "missing"
        guard current == expectedRevision else { throw AgentLibraryError.staleRevision }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(store)
        // A store larger than `readStorage` accepts would lock every later
        // read, edit and delete out; refuse the save and keep the old file.
        guard data.count <= AgentLibraryFiles.storageLimit(Self.resourceStorePath) else {
            throw AgentLibraryError.oversizedFile
        }
        try files.atomic(data, to: files.storageURL(Self.resourceStorePath))
        return AgentLibraryFiles.digest(data)
    }
    func resourceReceipts() throws -> [String: AgentResourceReceipt] {
        let stored = try files.readStorage(Self.resourceReceiptPath)
        resourceReceiptRevision = stored.map(AgentLibraryFiles.digest) ?? "missing"
        guard let stored else { return [:] }
        guard let receipts = try? JSONDecoder().decode([String: AgentResourceReceipt].self, from: stored) else {
            throw AgentLibraryError.invalidReceipt
        }
        for (key, receipt) in receipts {
            guard key == AgentResourceReceipt.key(receipt.kind, receipt.target, receipt.name),
                  AgentResourceFormatter.validName(receipt.name), receipt.kind.location(receipt.target) != nil,
                  receipt.fingerprint.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
                throw AgentLibraryError.invalidReceipt
            }
        }
        return receipts
    }
    func saveResourceReceipts(_ receipts: [String: AgentResourceReceipt]) throws {
        let current = try files.readStorage(Self.resourceReceiptPath).map(AgentLibraryFiles.digest) ?? "missing"
        guard current == resourceReceiptRevision else { throw AgentLibraryError.staleRevision }
        let data = try JSONEncoder().encode(receipts)
        try files.atomic(data, to: files.storageURL(Self.resourceReceiptPath))
        resourceReceiptRevision = AgentLibraryFiles.digest(data)
    }
}
