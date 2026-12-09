import Foundation

extension DeviceSyncLibraryService {
    func instructionMerge(_ comparison: Comparison, _ peer: Candidate) -> SyncLibraryInstructions.Merge {
        let local = comparison.local.map { String(decoding: $0.content, as: UTF8.self) } ?? ""
        let remote = String(decoding: peer.value.content, as: UTF8.self)
        let base = comparison.local.flatMap {
            journal.lineage[.instructions]?.commonBase(local: $0.version.hash, remote: peer.value.version.hash)
        }
        return SyncLibraryInstructions.merge(base: journal.instruction(base), local: local, remote: remote)
    }

    func instructionChoices(_ selection: DeviceSyncLibrarySelection, local: String?) -> [String: DeviceSyncLibrarySectionChoice] {
        guard let draft = journal.instructionResolution,
              draft.matches(device: selection.deviceID, remote: selection.hash, local: local) else { return [:] }
        return draft.choices
    }

    func applyAutomatically(_ comparison: Comparison) async throws -> Bool {
        guard !comparison.dismissed, comparison.issue == nil, comparison.notice == nil,
              let peer = comparison.leader else { return false }
        if comparison.relation == .same || comparison.relation == .localAhead { return false }
        let local = comparison.local?.version.hash
        if comparison.relation == .conflict, let contents = comparison.local?.content,
           comparison.peers.allSatisfy({ $0.value.content == contents }) {
            storeResolution(resolvedValue(contents, comparison: comparison), item: comparison.item)
            try await saveJournal()
            return true
        }
        var value = peer.value
        var action: DeviceSyncLibraryActivity.Action = .update
        switch comparison.item {
        case let .skill(name):
            guard comparison.relation == .remoteAhead,
                  journal.confirmed.contains(name) || peer.value.version.parents != nil else { return false }
        case .instructions:
            if comparison.relation == .conflict {
                guard let local, let base = journal.lineage[.instructions]?.commonBase(local: local, remote: peer.value.version.hash),
                      journal.instruction(base) != nil else { return false }
                let merge = instructionMerge(comparison, peer)
                guard merge.conflicts.isEmpty else { return false }
                value = resolvedValue(Data(try merge.text().utf8), comparison: comparison)
                action = .merge
            }
        case .setting:
            guard comparison.relation == .remoteAhead || comparison.relation == .remoteOnly else { return false }
        }
        try await apply(value, from: peer, to: comparison.item, expected: comparison.local, action: action, automatic: true)
        return true
    }

    func decide(_ action: DeviceSyncLibraryAction, comparisons: [Comparison]) async throws {
        switch action {
        case let .keepLocal(item, expectedHash, remoteHashes):
            guard preferences[item.scope],
                  let comparison = comparisons.first(where: { $0.item == item }),
                  comparison.local?.version.hash == expectedHash,
                  Set(comparison.peers.map { $0.value.version.hash }) == remoteHashes else { throw DeviceSyncLibraryError.changed }
            if let issue = comparison.issue { throw issue }
            guard let local = comparison.local else { throw DeviceSyncLibraryError.confirmationRequired }
            guard comparison.notice == nil else { throw DeviceSyncLibraryError.unavailable }
            if comparison.relation == .conflict || comparison.relation == .remoteAhead {
                storeResolution(resolvedValue(local.content, comparison: comparison), item: item)
                try await saveJournal()
            }
        case let .deferInstall(item, hashes):
            guard preferences.skills, case .skill = item,
                  let comparison = comparisons.first(where: { $0.item == item }), comparison.local == nil,
                  !hashes.isEmpty, Set(comparison.peers.map { $0.value.version.hash }) == hashes,
                  comparison.issue == nil, comparison.notice == nil else { throw DeviceSyncLibraryError.changed }
            journal.dismissed[item] = .init(local: nil, remotes: hashes)
            try await saveJournal()
        case let .acknowledgeRemoval(item, devices):
            guard let comparison = comparisons.first(where: { $0.item == item }),
                  comparison.local != nil, comparison.issue == nil, comparison.notice == nil,
                  !devices.isEmpty, comparison.removedBy == devices else { throw DeviceSyncLibraryError.changed }
            journal.acknowledgeRemoval(item, devices: devices)
            try await saveJournal()
        case let .removeLocal(item, expectedLocalHash, devices):
            guard preferences.skills, case let .skill(name) = item,
                  let comparison = comparisons.first(where: { $0.item == item }),
                  let local = comparison.local, local.version.hash == expectedLocalHash,
                  comparison.issue == nil, comparison.notice == nil,
                  !devices.isEmpty, comparison.removedBy == devices else { throw DeviceSyncLibraryError.changed }
            try Task.checkCancellation()
            guard !suspended else { throw DeviceSyncLibraryError.changed }
            try await skills.removeLibrarySkill(name, expected: SyncLibraryArchive.digest(local.content))
            journal.acknowledgeRemoval(item, devices: devices)
            journal.skillRemovalsToPublish = (journal.skillRemovalsToPublish ?? []).union([name])
            try await saveJournal()
        case let .confirmInstall(selection):
            guard case let .skill(name) = selection.item else { throw DeviceSyncLibraryError.invalidContent }
            let (comparison, candidate) = try selected(selection, comparisons: comparisons)
            if comparison.local?.version.hash == selection.hash, journal.confirmed.contains(name) { return }
            guard comparison.local == nil else { throw DeviceSyncLibraryError.changed }
            journal.confirmed.insert(name)
            try await apply(candidate.value, from: candidate, to: comparison.item, expected: nil, action: .install)
        case let .adopt(selection, expected):
            let (comparison, candidate) = try selected(selection, comparisons: comparisons)
            if comparison.local?.version.hash == selection.hash { return }
            guard comparison.local?.version.hash == expected else { throw DeviceSyncLibraryError.changed }
            if case let .skill(name) = comparison.item {
                guard comparison.local != nil || journal.confirmed.contains(name) else {
                    throw DeviceSyncLibraryError.confirmationRequired
                }
                journal.confirmed.insert(name)
            }
            let value = comparison.relation == .conflict || comparison.relation == .localAhead
                ? resolvedValue(candidate.value.content, comparison: comparison) : candidate.value
            try await apply(value, from: candidate, to: comparison.item, expected: comparison.local, action: .adopt)
        case let .keepBoth(selection):
            guard case let .skill(name) = selection.item else { throw DeviceSyncLibraryError.invalidContent }
            let (comparison, candidate) = try selected(selection, comparisons: comparisons)
            guard let local = comparison.local else { throw DeviceSyncLibraryError.confirmationRequired }
            let suffix = "-" + selection.hash.prefix(12)
            var stem = name
            while stem.utf8.count + suffix.utf8.count > 200 { stem.removeLast() }
            let alternative = stem + suffix
            let item = DeviceSyncLibraryItemID.skill(alternative)
            if let existing = comparisons.first(where: { $0.item == item }) {
                guard existing.local?.content == candidate.value.content else { throw DeviceSyncLibraryError.changed }
            } else {
                let copy = SyncLibraryValue(candidate.value.content)
                try await apply(copy, from: candidate, to: item, expected: nil, action: .keepBoth)
            }
            if comparison.relation == .conflict {
                storeResolution(resolvedValue(local.content, comparison: comparison), item: comparison.item)
                try await saveJournal()
            }
        case let .resolveInstructions(selection, expected, choices):
            guard selection.item == .instructions else { throw DeviceSyncLibraryError.invalidContent }
            let (comparison, candidate) = try selected(selection, comparisons: comparisons)
            if comparison.local?.version.hash == selection.hash { return }
            guard comparison.local?.version.hash == expected else { throw DeviceSyncLibraryError.changed }
            let merge = instructionMerge(comparison, candidate)
            let ids = Set(merge.conflicts.map(\.id))
            guard Set(choices.keys).isSubset(of: ids) else { throw DeviceSyncLibraryError.changed }
            let combined = instructionChoices(selection, local: expected).merging(choices) { _, next in next }
            journal.instructionResolution = .init(device: selection.deviceID, remote: selection.hash, local: expected,
                                                  choices: combined)
            try await saveJournal()
            guard ids.isSubset(of: combined.keys) else { return }
            let resolved = try merge.text(choices: combined)
            let value = resolvedValue(Data(resolved.utf8), comparison: comparison)
            try await apply(value, from: candidate, to: comparison.item, expected: comparison.local, action: .merge)
            journal.instructionResolution = nil
            try await saveJournal()
        case let .undo(id):
            if journal.receipts.contains(where: { $0.activity.id == id && $0.undone }) { return }
            guard let receipt = journal.receipts.last(where: { !$0.undone }),
                  receipt.activity.id == id else { throw DeviceSyncLibraryError.changed }
            let pending = SyncLibraryJournal.Pending(receipt: receipt, content: Data(), base: nil, undo: true)
            journal.pending = pending
            try await saveJournal()
            try await finish(pending)
        case .excludeSkill, .preferences:
            break
        }
    }

    func resolvedValue(_ content: Data, comparison: Comparison) -> SyncLibraryValue {
        var parents = Set(comparison.peers.map { $0.value.version.hash })
        if let local = comparison.local?.version.hash { parents.insert(local) }
        return journal.revision(content, parents: parents, item: comparison.item)
    }

    func storeResolution(_ value: SyncLibraryValue, item: DeviceSyncLibraryItemID) {
        journal.versions[item] = value.version
        journal.observe(value, item: item)
        journal.dismissed[item] = nil
        if item == .instructions { journal.instructionResolution = nil }
    }

    private func selected(_ selection: DeviceSyncLibrarySelection, comparisons: [Comparison]) throws -> (Comparison, Candidate) {
        guard preferences[selection.item.scope],
              let comparison = comparisons.first(where: { $0.item == selection.item }),
              let candidate = comparison.peers.first(where: {
                  $0.device == selection.deviceID && $0.value.version.hash == selection.hash
              }) else { throw DeviceSyncLibraryError.changed }
        if let issue = comparison.issue { throw issue }
        guard comparison.notice == nil else { throw DeviceSyncLibraryError.unavailable }
        return (comparison, candidate)
    }

    private func apply(_ value: SyncLibraryValue, from candidate: Candidate,
                       to item: DeviceSyncLibraryItemID, expected: SyncLibraryValue?,
                       action: DeviceSyncLibraryActivity.Action, automatic: Bool = false) async throws {
        if value.content == expected?.content {
            storeResolution(value, item: item)
            try await saveJournal()
            return
        }
        try Task.checkCancellation()
        var backup: URL?
        var previousSetting: Data?
        var previousRevision: String?
        var resultInstructionHash: String?
        switch item {
        case let .skill(name):
            if let expected { backup = try await skills.prepareLibrarySkillBackup(name, expected: SyncLibraryArchive.digest(expected.content)) }
        case .instructions:
            let library = try agentLibrary()
            let before = try await library.libraryInstructions()
            let privateText = try SyncLibraryInstructions(before.text ?? "")
            let hash = before.text.map { _ in SyncLibraryArchive.digest(Data(privateText.shared.utf8)) }
            guard hash == expected.map({ SyncLibraryArchive.digest($0.content) }) else { throw DeviceSyncLibraryError.changed }
            let merged = privateText.insertingPrivateBlocks(into: String(decoding: value.content, as: UTF8.self))
            guard try SyncLibraryInstructions(merged).shared.utf8.elementsEqual(value.content) else {
                throw DeviceSyncLibraryError.invalidContent
            }
            previousRevision = before.revision
            resultInstructionHash = SyncLibraryArchive.digest(Data(merged.utf8))
            backup = try await library.prepareLibraryInstructionsBackup(expectedRevision: before.revision)
        case .setting:
            guard let expected else { throw DeviceSyncLibraryError.changed }
            previousSetting = expected.content
            backup = await engine.store.databaseURL
        }
        let activity = DeviceSyncLibraryActivity(time: clock(), sourceDeviceID: candidate.device, item: item,
                                                  action: action, backupURL: backup, automatic: automatic)
        let receipt = SyncLibraryJournal.Receipt(activity: activity, previousHash: expected?.version.hash,
            resultHash: value.version.hash, previousSetting: previousSetting,
            resultSettingContentHash: item.scope == .settings ? SyncLibraryArchive.digest(value.content) : nil,
            previousInstructionRevision: previousRevision,
            resultInstructionHash: resultInstructionHash, sourceHash: candidate.value.version.hash,
            previousContentHash: expected.map { SyncLibraryArchive.digest($0.content) },
            resultContentHash: SyncLibraryArchive.digest(value.content))
        let pending = SyncLibraryJournal.Pending(receipt: receipt, content: value.content, base: value.version.base, undo: false, version: value.version)
        journal.pending = pending
        try await saveJournal()
        try await finish(pending)
    }

    func finish(_ operation: SyncLibraryJournal.Pending) async throws {
        try Task.checkCancellation()
        let receipt = operation.receipt
        guard active != nil, !suspended, journal.pending == operation else { throw DeviceSyncLibraryError.changed }
        do {
            if operation.undo { try await restore(receipt) }
            else { try await write(operation) }
        } catch DeviceSyncLibraryError.changed {
            journal.pending = nil
            try await saveJournal()
            throw DeviceSyncLibraryError.changed
        } catch AgentLibraryError.staleRevision {
            journal.pending = nil
            try await saveJournal()
            throw DeviceSyncLibraryError.changed
        }
        journal.applied(operation)
        try await saveJournal()
    }

    private func write(_ operation: SyncLibraryJournal.Pending) async throws {
        let receipt = operation.receipt
        switch operation.item {
        case let .skill(name):
            let defaults = try settings.skillInstallDefaults()
            _ = try await skills.applyLibrarySkill(name, content: operation.content, expected: receipt.previousContentHash ?? receipt.previousHash,
                                                   defaultApps: defaults.apps, syncMethod: defaults.method,
                                                   preparedBackup: receipt.activity.backupURL, operation: receipt.activity.id)
        case .instructions:
            let library = try agentLibrary()
            let before = try await library.libraryInstructions()
            if before.text.map({ SyncLibraryArchive.digest(Data($0.utf8)) }) == receipt.resultInstructionHash { return }
            guard let revision = receipt.previousInstructionRevision, revision == before.revision else {
                throw DeviceSyncLibraryError.changed
            }
            let localOnly = try SyncLibraryInstructions(before.text ?? "")
            let merged = localOnly.insertingPrivateBlocks(into: String(decoding: operation.content, as: UTF8.self))
            guard SyncLibraryArchive.digest(Data(merged.utf8)) == receipt.resultInstructionHash else {
                throw DeviceSyncLibraryError.changed
            }
            _ = try await library.writeLibraryInstructions(merged, expectedRevision: revision, backup: receipt.activity.backupURL)
        case let .setting(key):
            try settings.apply(key, content: operation.content, expected: receipt.previousSetting.map(SyncLibraryArchive.digest))
        }
    }

    private func restore(_ receipt: SyncLibraryJournal.Receipt) async throws {
        switch receipt.activity.item {
        case let .skill(name):
            if let location = receipt.activity.backupURL, let old = receipt.previousContentHash ?? receipt.previousHash {
                let contents = try await skills.libraryBackupContent(location, name: name)
                guard SyncLibraryArchive.digest(contents) == old else { throw DeviceSyncLibraryError.changed }
                _ = try await skills.applyLibrarySkill(name, content: contents, expected: receipt.resultContentHash ?? receipt.resultHash,
                                                       defaultApps: [], syncMethod: .auto, operation: receipt.activity.id)
            } else {
                try await skills.undoLibraryInstall(name, expected: receipt.resultContentHash ?? receipt.resultHash)
            }
        case .instructions:
            let library = try agentLibrary()
            let current = try await library.libraryInstructions()
            if current.revision == receipt.previousInstructionRevision { return }
            guard let location = receipt.activity.backupURL,
                  current.text.map({ SyncLibraryArchive.digest(Data($0.utf8)) }) == receipt.resultInstructionHash else {
                throw DeviceSyncLibraryError.changed
            }
            try await library.restoreLibraryInstructions(location, expectedRevision: current.revision)
        case let .setting(key):
            guard let value = receipt.previousSetting else { throw DeviceSyncLibraryError.unavailable }
            try settings.apply(key, content: value, expected: receipt.resultSettingContentHash)
        }
    }
}
