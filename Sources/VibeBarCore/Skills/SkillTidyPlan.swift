import Foundation

/// A read-only proposal. Pass its original items back in the user's confirmed
/// selections; apply revalidates their filesystem and registry evidence.
public struct SkillTidyPlan: Sendable {
    public let identical: [SkillTidyItem]
    public let differs: [SkillTidyItem]
    public let onlyInApp: [SkillTidyItem]
    public let brokenLinks: [SkillTidyItem]
}

public struct SkillTidyItem: Identifiable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case identical, differs, onlyInApp, brokenLink
    }

    public struct ID: Codable, Hashable, Sendable {
        public let app: SkillAppTarget
        public let directoryName: String
    }

    public let id: ID
    public var app: SkillAppTarget { id.app }
    public var directoryName: String { id.directoryName }
    public let kind: Kind
    /// For the existing version comparison and merge APIs.
    public let copy: SkillCopy?
    public let shared: SkillCopy?
    public let sharedSkillID: SkillID?
    public let brokenLinkTarget: String?

    let copyFingerprint: String?
    let sharedFingerprint: String?
    let unsharedPeers: [SkillAppTarget: String]
}

public enum SkillTidyChoice: String, Hashable, Sendable {
    case useShared, useCopy, keepBoth, removeBrokenLink
}

public struct SkillTidySelection: Hashable, Sendable {
    public let item: SkillTidyItem
    public let choice: SkillTidyChoice

    public init(_ item: SkillTidyItem, choice: SkillTidyChoice) {
        self.item = item
        self.choice = choice
    }
}

public struct SkillTidyBatchResult: Sendable {
    public let batchID: UUID
    public let items: [SkillTidyItemResult]
}

public struct SkillTidyItemResult: Identifiable, Sendable {
    public enum Status: Equatable, Sendable {
        case applied, undone, changed, failed(SkillTidyFailure)
    }

    public let id: SkillTidyItem.ID
    public let status: Status
}

public enum SkillTidyFailure: Error, Equatable, Sendable, LocalizedError {
    case invalidSelection, unavailable, batchNotFound, busy, filesystem

    public var errorDescription: String? {
        switch self {
        case .invalidSelection: L10n.Workbench.Skills.Tidy.Error.invalidSelection
        case .unavailable: L10n.Workbench.Skills.Tidy.Error.unavailable
        case .batchNotFound: L10n.Workbench.Skills.Tidy.Error.batchNotFound
        case .busy: L10n.Workbench.Skills.Tidy.Error.busy
        case .filesystem: L10n.Workbench.Skills.Tidy.Error.filesystem
        }
    }
}

public struct SkillTidyBatch: Identifiable, Sendable {
    public let id: UUID
    public let createdAt: Date
    /// Items an undo would still put back; ones already undone, or rolled
    /// back while the batch ran, are not counted.
    public let itemCount: Int
    public let interrupted: Bool
}

struct SkillTidyKeepBoth: Codable, Hashable, Sendable {
    let id: SkillTidyItem.ID
    let copyHash: String
    let sharedHash: String
}

struct SkillTidyPlanner: Sendable {
    struct Candidate: Sendable {
        var copy: SkillCopy
        let fingerprint: SkillTidyFingerprint
    }

    let homeDirectory: String
    let skills: [Skill]
    let syncMethod: SkillSyncMethod
    let keepBoth: Set<SkillTidyKeepBoth>
    var sharedRoot: URL { SkillAppCatalog.ssotDirectory(homeDirectory: homeDirectory) }

    func plan() throws -> SkillTidyPlan {
        let scanner = SkillCopyScanner(homeDirectory: homeDirectory)
        let engine = SkillSyncEngine(homeDirectory: homeDirectory)
        let records = Dictionary(grouping: skills, by: { $0.directory.lowercased() })
        var candidates: [String: [Candidate]] = [:]
        var broken: [SkillTidyItem] = []
        for app in SkillAppTarget.managedHarnesses where app.supportsProjection {
            let root = SkillAppCatalog.skillsDirectory(for: app, homeDirectory: homeDirectory)
            guard SkillFileSystem.kind(of: root) == .directory,
                  (try? SkillFileSystem.validateDirectoryAncestors(root, homeDirectory: homeDirectory)) != nil else { continue }
            for name in names(in: root) {
                try Task.checkCancellation()
                guard records[name.lowercased()]?.contains(where: \.isLinked) != true else { continue }
                let url = engine.destination(for: name, app: app)
                let id = SkillTidyItem.ID(app: app, directoryName: name)
                if SkillFileSystem.kind(of: url) == .symlink {
                    if let target = brokenTarget(of: url) {
                        broken.append(.init(
                            id: id, kind: .brokenLink, copy: nil, shared: nil,
                            sharedSkillID: records[name.lowercased()]?.first?.id, brokenLinkTarget: target,
                            copyFingerprint: nil, sharedFingerprint: nil, unsharedPeers: [:]
                        ))
                    }
                    continue
                }
                guard SkillFileSystem.kind(of: url) == .directory,
                      SkillFileSystem.kind(of: url.appendingPathComponent("SKILL.md")) == .regularFile,
                      var copy = scanner.copy(at: url, directoryName: name, location: .appFolder(app)),
                      let fingerprint = try? SkillDirectoryHasher.tidyFingerprint(directory: url) else { continue }
                copy.contentHash = fingerprint.legacy
                candidates[name.lowercased(), default: []].append(.init(copy: copy, fingerprint: fingerprint))
            }
        }

        let sharedNames = (try? SkillFileSystem.validateExistingDirectoryAncestors(
            sharedRoot.appendingPathComponent("placeholder"), homeDirectory: homeDirectory
        )) != nil ? Dictionary(grouping: names(in: sharedRoot), by: { $0.lowercased() }) : [:]
        var identical: [SkillTidyItem] = []
        var differs: [SkillTidyItem] = []
        var onlyInApp: [SkillTidyItem] = []
        for key in candidates.keys.sorted() {
            try Task.checkCancellation()
            guard let group = candidates[key], let name = group.first?.copy.directoryName,
                  group.allSatisfy({ $0.copy.directoryName == name }),
                  sharedNames[key].map({ $0 == [name] }) ?? true,
                  records[key].map({ $0.count == 1 && $0[0].directory == name }) ?? true else { continue }
            let record = records[key]?.first
            let source = engine.sourceDirectory(for: name)
            let shared: Candidate?
            do {
                shared = try captureShared(at: source, scanner: scanner)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
            let peers: [SkillAppTarget: String] = shared == nil
                ? Dictionary(uniqueKeysWithValues: group.compactMap { candidate in
                    candidate.copy.location.app.map { ($0, candidate.fingerprint.strict) }
                }) : [:]
            let hasCompetingCopies = Set(peers.values).count > 1
            for candidate in group {
                guard let app = candidate.copy.location.app else { continue }
                let id = SkillTidyItem.ID(app: app, directoryName: name)
                let kind: SkillTidyItem.Kind
                if let shared {
                    let match = candidate.fingerprint.strict == shared.fingerprint.strict
                    if match, syncMethod == .copy,
                       record?.apps[app]?.method == .copy,
                       record?.apps[app]?.contentHashAtCopy == candidate.fingerprint.legacy { continue }
                    if !match, keepBoth.contains(.init(
                        id: id, copyHash: candidate.fingerprint.strict, sharedHash: shared.fingerprint.strict
                    )) { continue }
                    kind = match ? .identical : .differs
                } else {
                    kind = hasCompetingCopies ? .differs : .onlyInApp
                }
                // Dates are only shown where the user has to pick a version.
                let dated = kind == .differs
                let item = SkillTidyItem(
                    id: id, kind: kind, copy: dated ? withChangeDate(candidate.copy) : candidate.copy,
                    shared: dated ? shared.map { withChangeDate($0.copy) } : shared?.copy,
                    sharedSkillID: record?.id, brokenLinkTarget: nil,
                    copyFingerprint: candidate.fingerprint.strict, sharedFingerprint: shared?.fingerprint.strict,
                    unsharedPeers: peers
                )
                switch kind {
                case .identical: identical.append(item)
                case .differs: differs.append(item)
                case .onlyInApp: onlyInApp.append(item)
                case .brokenLink: break
                }
            }
        }
        try Task.checkCancellation()
        return .init(identical: identical, differs: differs, onlyInApp: onlyInApp, brokenLinks: broken)
    }

    func brokenTarget(of url: URL) -> String? {
        guard let target = SkillFileSystem.lexicalSymlinkTarget(of: url),
              target.path != sharedRoot.standardizedFileURL.path,
              SkillAppCatalog.isPath(target, under: sharedRoot),
              (try? SkillFileSystem.validateExistingDirectoryAncestors(target, homeDirectory: homeDirectory)) != nil,
              SkillFileSystem.presence(of: target) == .absent
        else { return nil }
        return try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)
    }

    private func withChangeDate(_ copy: SkillCopy) -> SkillCopy {
        var copy = copy
        copy.modifiedAt = try? SkillDirectoryHasher.tidyTreeMetadata(directory: copy.url).newestModification
        return copy
    }

    private func names(in root: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter(SkillPathValidator.isValid).sorted()
    }

    private func captureShared(at url: URL, scanner: SkillCopyScanner) throws -> Candidate? {
        try SkillFileSystem.validateExistingDirectoryAncestors(url, homeDirectory: homeDirectory)
        switch SkillFileSystem.presence(of: url) {
        case .absent:
            return nil
        case .present(.directory):
            guard SkillFileSystem.kind(of: url.appendingPathComponent("SKILL.md")) == .regularFile,
                  var copy = scanner.sharedCopy(directoryName: url.lastPathComponent) else {
                throw SkillTidyFailure.unavailable
            }
            let fingerprint = try SkillDirectoryHasher.tidyFingerprint(directory: url)
            copy.contentHash = fingerprint.legacy
            return Candidate(copy: copy, fingerprint: fingerprint)
        default:
            throw SkillTidyFailure.unavailable
        }
    }
}
