import Combine
import Foundation
import VibeBarCore

/// State behind the Tidy Up sheet, one per presentation.
///
/// It is separate from `SkillsManagerModel` so the page's two-second reload
/// cannot touch the open sheet: the plan is read when the sheet opens and
/// again when a comparison closes, never on that timer. Everything stored is
/// data; the sheet derives every sentence, so a language change shows.
@MainActor
final class SkillTidyModel: ObservableObject {
    enum Phase {
        case loading
        case loadFailed
        case planning
        case working(SkillTidyReport.Action)
        case finished(SkillTidyReport)
    }

    @Published private(set) var phase = Phase.loading
    @Published private(set) var draft: SkillTidyDraft?
    /// The tidy-up the first view offers to undo: one that was interrupted,
    /// else the latest.
    @Published private(set) var previous: SkillTidyBatch?
    /// Why the last apply or undo could not run at all.
    @Published private(set) var failure: SkillTidyFailure?
    /// Rows of the plan whose skill has a copies sheet to open.
    @Published private(set) var comparable: Set<SkillID> = []
    /// Bumped to read the plan again; the sheet's `.task(id:)` follows it, so
    /// closing the sheet cancels the read.
    @Published private(set) var loadRevision = 0

    let manager: SkillsManagerModel

    init(manager: SkillsManagerModel) {
        self.manager = manager
    }

    var isWorking: Bool {
        if case .working = phase { true } else { false }
    }

    var isFinished: Bool {
        if case .finished = phase { true } else { false }
    }

    // MARK: - Plan

    func reload() {
        if case .loadFailed = phase { phase = .loading }
        loadRevision &+= 1
    }

    /// A plan already on screen stays until the new one replaces it.
    func load() async {
        guard !isWorking, !isFinished else { return }
        let batches = await manager.tidyBatches()
        do {
            let plan = try await manager.tidyPlan()
            guard !Task.isCancelled, !isWorking, !isFinished else { return }
            draft = SkillTidyDraft(plan: plan, keeping: draft)
            comparable = Set(manager.skills.map(\.id))
            previous = batches.first(where: \.interrupted) ?? batches.first
            phase = .planning
            runDemoStep()
        } catch {
            guard !Task.isCancelled, !isWorking, !isFinished else { return }
            previous = batches.first(where: \.interrupted) ?? batches.first
            phase = .loadFailed
        }
    }

    func edit(_ change: (inout SkillTidyDraft) -> Void) {
        guard case .planning = phase, var draft else { return }
        change(&draft)
        self.draft = draft
    }

    // MARK: - Actions

    func apply() {
        guard case .planning = phase, let selections = draft?.selections, !selections.isEmpty else { return }
        run(.apply) { [manager] in
            let result = try await manager.applyTidy(selections)
            let batch = await manager.tidyBatches().first { $0.id == result.batchID }
            return SkillTidyReport(action: .apply, result: result, batch: batch)
        }
    }

    func undo(_ batchID: UUID) {
        guard !isWorking else { return }
        run(.undo) { [manager] in
            let batch = await manager.tidyBatches().first { $0.id == batchID }
            let result = try await manager.undoTidy(batchID)
            return SkillTidyReport(action: .undo, result: result, batch: batch)
        }
    }

    /// Not tied to the sheet's lifetime: once files are moving, the run ends
    /// on its own terms.
    private func run(_ action: SkillTidyReport.Action, _ body: @MainActor @escaping () async throws -> SkillTidyReport) {
        failure = nil
        phase = .working(action)
        Task {
            do {
                phase = .finished(try await body())
                runDemoStep()
            } catch {
                // It may have stopped part-way: read the disk again, and the
                // interrupted batch it left is offered for restoring.
                failure = error as? SkillTidyFailure ?? .filesystem
                phase = draft == nil ? .loading : .planning
                loadRevision &+= 1
            }
        }
    }

    /// Reproducible screenshots of the result view, gated by the synthetic
    /// home: `VIBEBAR_DEMO_SKILL_TIDY=result` applies the plan as it opens,
    /// `undo` also takes it back.
    private func runDemoStep() {
        guard DemoMode.isEnabled,
              let step = ProcessInfo.processInfo.environment["VIBEBAR_DEMO_SKILL_TIDY"] else { return }
        switch phase {
        case .planning where step == "result" || step == "undo":
            apply()
        case let .finished(report) where step == "undo" && report.canUndo:
            undo(report.batchID)
        default:
            break
        }
    }
}
