import Foundation
import XCTest
@testable import VibeBarCore

final class SkillTidyDraftTests: XCTestCase {
    private func item(
        _ app: SkillAppTarget, _ name: String, _ kind: SkillTidyItem.Kind, shared: Bool = true, content: String = "copy"
    ) -> SkillTidyItem {
        func copy(_ location: SkillCopy.Location, _ hash: String) -> SkillCopy {
            SkillCopy(
                directoryName: name, name: name.capitalized, description: nil, location: location,
                url: URL(fileURLWithPath: "/Users/example/\(location)/\(name)"), contentHash: hash
            )
        }
        return SkillTidyItem(
            id: .init(app: app, directoryName: name), kind: kind,
            copy: kind == .brokenLink ? nil : copy(.appFolder(app), content),
            shared: shared ? copy(.shared, "shared") : nil,
            sharedSkillID: nil, brokenLinkTarget: kind == .brokenLink ? "gone" : nil,
            copyFingerprint: content, sharedFingerprint: shared ? "shared" : nil, unsharedPeers: [:]
        )
    }

    private func plan(
        identical: [SkillTidyItem] = [], differs: [SkillTidyItem] = [],
        onlyInApp: [SkillTidyItem] = [], brokenLinks: [SkillTidyItem] = []
    ) -> SkillTidyPlan {
        SkillTidyPlan(identical: identical, differs: differs, onlyInApp: onlyInApp, brokenLinks: brokenLinks)
    }

    private func pairs(_ draft: SkillTidyDraft) -> [String] {
        draft.selections.map { "\($0.item.app.rawValue)/\($0.item.directoryName):\($0.choice.rawValue)" }
    }

    func testStartsWithEverythingThatNeedsNoDecision() {
        let draft = SkillTidyDraft(plan: plan(
            identical: [item(.claude, "same", .identical)],
            differs: [
                item(.claude, "edited", .differs),
                item(.claude, "rival", .differs, shared: false), item(.grok, "rival", .differs, shared: false),
            ],
            onlyInApp: [item(.gemini, "sole", .onlyInApp, shared: false)],
            brokenLinks: [item(.cursor, "dead", .brokenLink, shared: false)]
        ))
        XCTAssertEqual(pairs(draft), ["claude/same:useShared", "gemini/sole:useCopy", "cursor/dead:removeBrokenLink"])
        XCTAssertEqual(draft.conflicts.map(\.directoryName), ["edited"])
        XCTAssertEqual(draft.contests.map(\.directoryName), ["rival"])
        XCTAssertEqual(draft.name(for: .init(app: .claude, directoryName: "same")), "Same")
        XCTAssertEqual(draft.name(for: .init(app: .cursor, directoryName: "dead")), "dead")
        XCTAssertFalse(draft.isEmpty)
        XCTAssertTrue(SkillTidyDraft(plan: plan()).isEmpty)
    }

    func testSectionAndItemCheckboxes() {
        let items = [item(.claude, "a", .identical), item(.claude, "b", .identical), item(.grok, "a", .identical)]
        var draft = SkillTidyDraft(plan: plan(identical: items))
        draft.setIncluded(false, items[1])
        XCTAssertEqual(draft.includedCount(in: .identical), 2)
        XCTAssertEqual(pairs(draft), ["claude/a:useShared", "grok/a:useShared"])
        draft.setIncluded(false, section: .identical)
        XCTAssertEqual(draft.selectedCount, 0)
        XCTAssertEqual(draft.includedCount(in: .identical), 0)
        draft.setIncluded(true, section: .identical)
        XCTAssertEqual(draft.selectedCount, 3)
    }

    func testAWinnerTakesTheSharedPlaceAndTheOthersFollowIt() {
        let items = [SkillAppTarget.codex, .claude, .grok].map { item($0, "rival", .differs, shared: false) }
        var draft = SkillTidyDraft(plan: plan(differs: items))
        XCTAssertEqual(draft.selectedCount, 0)
        draft.setWinner(.claude, in: draft.contests[0])
        XCTAssertEqual(pairs(draft), ["codex/rival:useShared", "claude/rival:useCopy", "grok/rival:useShared"])
        draft.setWinner(.cursor, in: draft.contests[0])
        XCTAssertEqual(draft.selectedCount, 0, "Only a harness that has a version can win")
        draft.setWinner(.claude, in: draft.contests[0])
        draft.setWinner(nil, in: draft.contests[0])
        XCTAssertEqual(draft.selectedCount, 0)
    }

    func testOnlyOneCopyOfANameBecomesTheSharedOne() {
        let claude = item(.claude, "edited", .differs), grok = item(.grok, "edited", .differs, content: "other")
        let unrelated = item(.grok, "another", .differs)
        var draft = SkillTidyDraft(plan: plan(differs: [claude, grok, unrelated]))
        draft.setChoice(.useCopy, for: unrelated)
        draft.setChoice(.useCopy, for: claude)
        draft.setChoice(.useCopy, for: grok)
        XCTAssertEqual(draft.choices, [grok.id: .useCopy, unrelated.id: .useCopy])
        draft.setChoice(.useShared, for: claude)
        XCTAssertEqual(draft.choices[grok.id], .useCopy)
        draft.setChoice(nil, for: grok)
        XCTAssertNil(draft.choices[grok.id])
    }

    func testReplacingTheSharedCopyComesLast() {
        let winner = item(.claude, "alpha", .differs), other = item(.grok, "alpha", .differs, content: "other")
        var draft = SkillTidyDraft(plan: plan(identical: [item(.cursor, "alpha", .identical)], differs: [winner, other]))
        draft.setChoice(.useCopy, for: winner)
        draft.setChoice(.useShared, for: other)
        XCTAssertEqual(pairs(draft), ["cursor/alpha:useShared", "grok/alpha:useShared", "claude/alpha:useCopy"])
    }

    func testARereadPlanKeepsThePicksThatStillApply() {
        let kept = item(.claude, "kept", .differs), edited = item(.claude, "edited", .differs)
        let gone = item(.claude, "gone", .identical), same = item(.claude, "same", .identical)
        let rivals = [item(.codex, "rival", .differs, shared: false), item(.grok, "rival", .differs, shared: false)]
        var draft = SkillTidyDraft(plan: plan(identical: [gone, same], differs: [kept, edited] + rivals))
        draft.setIncluded(false, gone)
        draft.setIncluded(false, same)
        draft.setChoice(.keepBoth, for: kept)
        draft.setChoice(.useCopy, for: edited)
        draft.setWinner(.grok, in: draft.contests[0])

        let reread = SkillTidyDraft(
            plan: plan(identical: [same], differs: [kept, item(.claude, "edited", .differs, content: "newer")] + rivals),
            keeping: draft
        )
        XCTAssertEqual(reread.excluded, [same.id])
        XCTAssertEqual(reread.choices, [kept.id: .keepBoth], "A choice made about older content is asked again")
        XCTAssertEqual(reread.winners, ["rival": .grok])
        XCTAssertEqual(reread.selectedCount, 3)
    }

    /// The order the draft promises, run for real: every item lands, and one
    /// undo puts all of it back.
    func testADraftAppliesAndUndoesAsOneBatch() async throws {
        let home = try SkillTestHome()
        let service = SkillsService(homeDirectory: home.path)
        func copy(_ app: SkillAppTarget, _ name: String, _ data: String) throws {
            try home.makeSkillDirectory(
                at: home.appDirectory(app).appendingPathComponent(name), extraFiles: ["data": data]
            )
        }
        try home.makeSSOTSkill("alpha", extraFiles: ["data": "shared"])
        try copy(.cursor, "alpha", "shared")
        try copy(.claude, "alpha", "mine")
        try copy(.grok, "alpha", "other")
        try copy(.claude, "rival", "one")
        try copy(.grok, "rival", "two")
        try copy(.gemini, "sole", "only")
        let before = home.lstatSnapshot().filter { !$0.key.contains(".vibebar") }

        var draft = SkillTidyDraft(plan: try await service.tidyPlan())
        for item in draft.conflicts {
            XCTAssertNotNil(item.copy?.modifiedAt)
            XCTAssertNotNil(item.shared?.modifiedAt)
            draft.setChoice(item.app == .claude ? .useCopy : .useShared, for: item)
        }
        draft.setWinner(.grok, in: try XCTUnwrap(draft.contests.first))
        XCTAssertEqual(draft.selectedCount, 6)
        let result = try await service.applyTidy(draft.selections)
        let batch = service.tidyBatches().first
        let applied = SkillTidyReport(action: .apply, result: result, batch: batch)
        XCTAssertEqual(applied.doneCount, 6, "\(result.items)")
        XCTAssertTrue(applied.canUndo)
        XCTAssertEqual(home.contents(of: home.ssot.appendingPathComponent("alpha/data")), "mine")
        XCTAssertEqual(home.contents(of: home.ssot.appendingPathComponent("rival/data")), "two")
        let again = try await service.tidyPlan()
        XCTAssertTrue(SkillTidyDraft(plan: again).isEmpty)

        let undone = SkillTidyReport(action: .undo, result: try await service.undoTidy(result.batchID), batch: batch)
        XCTAssertEqual(undone.doneCount, 6)
        XCTAssertFalse(undone.canUndo)
        XCTAssertEqual(Set(home.lstatSnapshot().filter { !$0.key.contains(".vibebar") }.keys), Set(before.keys))
        XCTAssertTrue(service.tidyBatches().isEmpty, "An undone tidy-up is no longer offered")
    }

    func testReportSortsResultsAndDoesNotCountRolledBackItemsAsRestored() {
        let ids = ["a", "b", "c", "d"].map { SkillTidyItem.ID(app: .claude, directoryName: $0) }
        let statuses: [SkillTidyItemResult.Status] = [.applied, .changed, .failed(.filesystem), .applied]
        let id = UUID()
        let apply = SkillTidyReport(
            action: .apply,
            result: .init(batchID: id, items: zip(ids, statuses).map { .init(id: $0, status: $1) }),
            batch: .init(id: id, createdAt: .now, itemCount: 2, interrupted: false)
        )
        XCTAssertEqual(apply.doneCount, 2)
        XCTAssertEqual(apply.changed, [ids[1]])
        XCTAssertEqual(apply.failed.map(\.id), [ids[2]])
        XCTAssertTrue(apply.canUndo)

        let undo = SkillTidyReport(
            action: .undo,
            result: .init(batchID: id, items: [ids[3], ids[2], ids[0]].map { .init(id: $0, status: .undone) }),
            batch: .init(id: id, createdAt: .now, itemCount: 2, interrupted: false)
        )
        XCTAssertEqual(undo.doneCount, 2)

        let nothing = SkillTidyReport(
            action: .apply, result: .init(batchID: id, items: [.init(id: ids[0], status: .changed)]), batch: nil
        )
        XCTAssertEqual(nothing.doneCount, 0)
        XCTAssertFalse(nothing.canUndo)
    }
}
