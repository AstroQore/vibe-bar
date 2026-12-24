import Darwin
import Foundation

/// One session's result from `SessionTrasher`.
public struct SessionTrashOutcome: Sendable, Hashable {
    public let outcome: SessionDeleteOutcome
    /// The files could not go to the Trash because the volume has none (or
    /// refuses it). Nothing was removed permanently in their place; the
    /// caller asks the user whether to delete them for good instead.
    public let trashUnavailable: Bool

    public init(outcome: SessionDeleteOutcome, trashUnavailable: Bool = false) {
        self.outcome = outcome
        self.trashUnavailable = trashUnavailable
    }
}

/// Moves whole sessions to the system Trash on explicit user request.
///
/// The recoverable twin of agent-session-kit's `SessionDeleter`, with every
/// one of its checks (`AGENTS.md` § 5): an adapter must claim the provider
/// and plan the removal; every target and every provider root is
/// canonicalized and each target must resolve strictly below a root; a
/// target that is itself a symlink is refused; and the session file is
/// re-parsed immediately before anything moves, so a stale summary cannot
/// trash a different session. The only difference is the last step: each
/// planned path — the log and its companion files or folder — goes through
/// `moveToTrash` (`FileManager.trashItem` in production) instead of being
/// removed. The session file itself moves last, so a failure part-way leaves
/// it in place and a retry still re-validates it.
///
/// When the Trash is unavailable this never falls back to removing the file
/// on its own: the outcome says so and the caller decides.
public struct SessionTrasher: Sendable {
    public typealias MoveToTrash = @Sendable (URL) throws -> Void

    private let homeDirectory: String
    private let moveToTrash: MoveToTrash

    public init(
        homeDirectory: String = RealHomeDirectory.path,
        moveToTrash: @escaping MoveToTrash = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    ) {
        self.homeDirectory = homeDirectory
        self.moveToTrash = moveToTrash
    }

    public func trash(_ summaries: [SessionSummary], registry: SessionProviderRegistry) -> [SessionTrashOutcome] {
        summaries.map { trash(one: $0, registry: registry) }
    }

    private func trash(one summary: SessionSummary, registry: SessionProviderRegistry) -> SessionTrashOutcome {
        func failed(_ reason: SessionDeleteError, unavailable: Bool = false) -> SessionTrashOutcome {
            SessionTrashOutcome(outcome: .failed(summary, reason), trashUnavailable: unavailable)
        }
        guard let adapter = registry.adapter(for: summary.provider) else { return failed(.unsupportedProvider) }

        guard adapter.supportsDeletion(for: summary) else { return failed(.providerIsReadOnly(summary.provider)) }

        let plan: SessionDeletionPlan
        do {
            plan = try adapter.deletionPlan(for: summary, homeDirectory: homeDirectory)
        } catch let error as SessionDeleteError {
            return failed(error)
        } catch {
            return failed(.validationUnreadable)
        }
        guard !plan.pathsToRemove.isEmpty else { return failed(.validationUnreadable) }

        let roots = adapter.roots(homeDirectory: homeDirectory)
            .map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
        guard !roots.isEmpty else { return failed(.pathEscapesProviderRoot) }

        for path in plan.pathsToRemove + [plan.validationSourcePath] {
            guard SessionPathFence.isContained(path, in: roots) else { return failed(.pathEscapesProviderRoot) }
            if SessionPathFence.isSymbolicLink(path) { return failed(.symlinkedTarget) }
        }

        guard let reparsed = try? adapter.extractMetadata(fileURL: URL(fileURLWithPath: plan.validationSourcePath)) else {
            return failed(.validationUnreadable)
        }
        guard reparsed.sessionID == plan.expectedSessionID else { return failed(.sessionIDMismatch) }

        // Companions first, the validated session file last.
        let ordered = plan.pathsToRemove.filter { $0 != plan.validationSourcePath }
            + plan.pathsToRemove.filter { $0 == plan.validationSourcePath }
        for path in ordered {
            guard FileManager.default.fileExists(atPath: path) else { continue }
            do {
                try moveToTrash(URL(fileURLWithPath: path))
            } catch {
                let name = URL(fileURLWithPath: path).lastPathComponent
                return failed(.removalFailed(name), unavailable: Self.isTrashUnavailable(error))
            }
        }
        return SessionTrashOutcome(outcome: .succeeded(summary))
    }

    /// The errors `trashItem` raises for a volume with no Trash, as opposed
    /// to a permission or I/O failure a permanent delete would hit as well.
    public static func isTrashUnavailable(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain,
           [NSFeatureUnsupportedError, NSFileWriteUnsupportedSchemeError].contains(nsError.code) {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain, [Int(ENOTSUP), Int(EXDEV)].contains(nsError.code) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isTrashUnavailable(underlying)
        }
        return false
    }
}

extension SessionDeletionCascade {
    /// What to offer for permanent deletion after a Trash pass that the
    /// volume refused for some files: those files, and the sessions they held
    /// back — but never a Codex session that still has an Auto Review left
    /// on disk for any *other* reason (a symlink, a changed id, a permission
    /// error). Deleting that session for good would orphan the review, the
    /// state the cascade exists to prevent. `nil` when nothing qualifies.
    public static func permanentFollowUp(
        after plan: Plan,
        outcomes: [SessionDeleteOutcome],
        trashUnavailable: Set<String>
    ) -> Plan? {
        let removed = Set(outcomes.filter(\.success).map(\.summary.id))
        let reviews = plan.reviews.filter { trashUnavailable.contains($0.id) && !removed.contains($0.id) }
        let retrying = Set(reviews.map(\.id))
        var waiting: Set<String> = []
        var stuck: Set<String> = []
        for review in plan.reviews where !removed.contains(review.id) {
            guard let parent = SessionVisibleRows.reviewParentID(of: review) else { continue }
            if retrying.contains(review.id) { waiting.insert(parent) } else { stuck.insert(parent) }
        }
        let selected = plan.selected.filter { summary in
            guard !removed.contains(summary.id) else { return false }
            let isParent = summary.provider == .codex && SessionVisibleRows.reviewParentID(of: summary) == nil
            if isParent, stuck.contains(summary.sessionID) { return false }
            return trashUnavailable.contains(summary.id) || (isParent && waiting.contains(summary.sessionID))
        }
        // A review retried without its session would be fine on its own, but
        // one whose session is staying for another reason stays with it.
        let keptReviews = reviews.filter { review in
            guard let parent = SessionVisibleRows.reviewParentID(of: review) else { return true }
            return !stuck.contains(parent)
        }
        guard !selected.isEmpty || !keptReviews.isEmpty else { return nil }
        return Plan(selected: selected, reviews: keptReviews)
    }
}
