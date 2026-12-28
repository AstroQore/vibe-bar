import XCTest
@testable import VibeBarCore

final class SharedUsageSurfaceTests: XCTestCase {
    private typealias Unified = L10n.Settings.DeviceSync.Unified
    private let names = ["local": "Laptop", "peer": "Studio", "writer": "Build New"]
    private let now = Date(timeIntervalSince1970: 1_900_000_000)

    private func state(_ badge: SharedUsageState.Badge = .current, _ notice: SharedUsageState.Notice? = nil,
                       here: Bool = false, enabled: Bool = true, machines: [SharedUsageState.Machine] = [],
                       questions: [SharedUsageState.Question] = [], incomplete: Set<String> = []) -> SharedUsageState {
        var state = SharedUsageState(available: true)
        state.enabled = enabled
        state.localDevice = "local"
        state.publisher = here ? "local" : "peer"
        state.publisherName = here ? "Laptop" : "Studio"
        state.isPublisher = here
        state.generatedAt = now.addingTimeInterval(-180)
        state.badge = badge
        state.notice = notice
        state.machines = machines
        state.questions = questions
        state.incomplete = incomplete
        return state
    }

    private func surface(_ state: SharedUsageState) throws -> SharedUsageSurface {
        try XCTUnwrap(SharedUsageSurface(state, names: names))
    }

    private func machine(_ id: String = "s-1", importer: String? = nil,
                         _ sharing: SharedUsageState.Machine.Sharing) -> SharedUsageState.Machine {
        .init(id: id, workspace: UUID(), producer: UUID(), name: "build-01", importer: importer, sharing: sharing)
    }

    private func member(_ shared: SharedUsageState) -> DeviceSyncPresentation {
        let details = [
            SyncDeviceInfo(id: "local", name: "Laptop", platform: "macos", version: "1.0", at: 1_900_000_000, isLocal: true, state: .current),
            SyncDeviceInfo(id: "peer", name: "Studio", platform: "macos", version: "1.0", at: 1_900_000_000, isLocal: false, state: .current),
        ]
        var presentation = DeviceSyncPresentation(status: SyncDeviceSnapshot(local: .current, details: details))
        presentation.sharedUsage = shared
        return presentation
    }

    func testUnavailableShowsNothingAndChangesNothing() {
        XCTAssertNil(SharedUsageSurface(.unavailable, names: names))
        let presentation = member(.unavailable)
        XCTAssertNil(SharedUsageSurface(presentation, names: names))
        XCTAssertTrue(presentation.attentionItems.isEmpty)
        XCTAssertEqual(DeviceSyncRangeRow.rows(presentation, isSyncing: false),
                       DeviceSyncRangeRow.rows(DeviceSyncPresentation(status: presentation.status), isSyncing: false))
    }

    func testHiddenOutsideAGroupAndWithUsageOff() {
        var outside = DeviceSyncPresentation()
        outside.sharedUsage = state()
        XCTAssertNil(SharedUsageSurface(outside, names: names))
        var off = member(state())
        XCTAssertNotNil(SharedUsageSurface(off, names: names))
        off.preferences.syncUsage = false
        XCTAssertNil(SharedUsageSurface(off, names: names))
    }

    func testEveryBadge() throws {
        let expected: [(SharedUsageState.Badge, String, DeviceSyncTone)] = [
            (.current, L10n.Settings.DeviceSync.State.current, .good),
            (.catchingUp, L10n.Settings.DeviceSync.State.incomplete, .active),
            (.offline, L10n.Settings.DeviceSync.State.offline, .quiet),
            (.attention, L10n.Status.Overview.needsAttention, .attention),
            (.failed, L10n.Settings.DeviceSync.Range.State.failed, .attention),
        ]
        for (badge, label, tone) in expected {
            let chip = try surface(state(badge)).chip
            XCTAssertEqual(chip.label, label)
            XCTAssertEqual(chip.tone, tone)
        }
        let off = try surface(state(enabled: false))
        XCTAssertEqual(off.chip.label, L10n.Common.off)
        XCTAssertNil(off.countedBy(now: now))
        XCTAssertEqual(off.overviewNotes, [L10n.Popover.Overview.Devices.note])
    }

    func testEveryProblemHasASentenceAndOneThingToDo() throws {
        typealias Row = (SharedUsageState.Problem, SharedUsageState.Action, String, String, SharedUsageSurface.Notice.Action)
        let rows: [Row] = [
            (.storage, .retry, L10n.Settings.DeviceSync.Range.Error.storage, L10n.Common.retryNow, .run(.retry)),
            (.conflict, .useLocal, Unified.conflict, Unified.useLocal, .run(.disable)),
            (.missingEvidence, .takeOver, Unified.Lost.title, Unified.Lost.confirm, .run(.recount)),
            (.missingEvidence, .useLocal, Unified.Lost.title, Unified.useLocal, .run(.disable)),
            (.unsupported, .updateApp, Unified.update, L10n.Settings.checkForUpdates, .checkForUpdates),
            (.price, .reviewPrice, Unified.Price.title, L10n.Settings.DeviceSync.Attention.openItem, .run(.takeOver)),
            (.loss, .takeOver, Unified.Lost.title, Unified.Lost.confirm, .run(.recount)),
            (.loss, .reviewLoss, Unified.Lost.title, Unified.Lost.confirm, .run(.recount)),
            (.removed, .takeOver, Unified.removed(device: "Studio"), Unified.countHere, .run(.takeOver)),
            (.failure("x"), .retry, L10n.Settings.DeviceSync.Error.unexpected, L10n.Common.retryNow, .run(.retry)),
        ]
        for (problem, action, text, button, run) in rows {
            let shown = try surface(state(.attention, .init(problem: problem, action: action)))
            let notice = try XCTUnwrap(shown.notice, "\(problem)")
            XCTAssertEqual(notice.text, text, "\(problem)")
            XCTAssertEqual(notice.buttonTitle, button, "\(problem)")
            XCTAssertEqual(notice.action, run, "\(problem)")
            XCTAssertFalse(shown.canCountHere, "one thing to do at a time")
        }
        let retry = SharedUsageSurface.Notice(retrying: .takeOver)
        XCTAssertEqual(retry.buttonTitle, L10n.Common.retryNow)
        XCTAssertEqual(retry.action, .run(.takeOver))
    }

    func testQuestionsWaitOnTheCountingMacOnly() throws {
        let question = SharedUsageState.Question(subject: "s-1", writer: "writer", from: 1_899_000_000)
        let here = state(.attention, .init(problem: .decision, action: .answer), here: true,
                         machines: [machine(importer: "local", .sharing)], questions: [question])
        XCTAssertEqual(try surface(here).notice?.action, .review)
        XCTAssertEqual(try surface(here).notice?.text, L10n.Settings.DeviceSync.Attention.title(count: 1))
        let presentation = member(here)
        XCTAssertEqual(presentation.attentionCount, 1)
        let group = try XCTUnwrap(DeviceSyncAttentionGroup.groups(presentation.attentionItems, names: names).first)
        XCTAssertEqual(group.title, Unified.title)
        let row = try XCTUnwrap(group.rows.first)
        XCTAssertEqual(row.title, "build-01")
        XCTAssertEqual(row.place, .sharedUsage)
        XCTAssertTrue(row.problem.contains("Build New") && row.problem.contains("build-01"), row.problem)
        XCTAssertEqual(row.choices.map(\.title), [Unified.Link.same, Unified.Link.different])
        XCTAssertEqual(row.choices.map(\.action), [.answerSharedUsage(question, sameMachine: true),
                                                   .answerSharedUsage(question, sameMachine: false)])
        XCTAssertTrue(row.isAnswered(by: .answer(question, sameMachine: false)))
        XCTAssertFalse(row.isAnswered(by: .takeOver))
        XCTAssertFalse(DeviceSyncRangeRow.rows(presentation, isSyncing: false).contains { $0.state == .needsAttention(1) },
                       "the usage row is not the one that waits")

        let elsewhere = state(.attention, .init(problem: .decision, action: .waitForOwner("peer")), questions: [question])
        let shown = try surface(elsewhere)
        XCTAssertNil(shown.notice)
        XCTAssertEqual(shown.answerOn, "Studio")
        XCTAssertEqual(shown.chip.tone, .quiet)
        XCTAssertTrue(shown.canCountHere)
        XCTAssertEqual(member(elsewhere).attentionCount, 0)
    }

    func testMachines() throws {
        let rows = try surface(state(machines: [
            machine("a", .localOnly), machine("b", importer: "local", .sharing), machine("c", importer: "local", .withdrawn),
            machine("d", importer: "peer", .sharing), machine("e", importer: "peer", .withdrawn), machine("f", importer: "local", .paused),
        ], incomplete: ["a", "b"])).machines
        XCTAssertEqual(rows.map(\.isShared), [false, true, false, true, false, true])
        XCTAssertEqual(rows.map(\.canChange), [true, true, true, true, false, true])
        XCTAssertEqual(rows.map(\.sharedFrom), [nil, nil, nil, "Studio", "Studio", nil])
        XCTAssertEqual(rows.map(\.needsAttention), [false, false, false, false, false, true])
        XCTAssertEqual(rows.map(\.isIncomplete), [false, true, false, false, false, false])
    }

    func testOverviewSaysWhatIsMissing() throws {
        let shown = try surface(state(machines: [machine(importer: "local", .sharing)], incomplete: ["s-1", "peer"]))
        XCTAssertEqual(shown.overviewNotes, [L10n.Popover.Overview.Devices.unifiedNote,
            L10n.Popover.Overview.Devices.incomplete(device: "build-01"), L10n.Popover.Overview.Devices.incomplete(device: "Studio")])
        var waiting = state()
        waiting.generatedAt = nil
        XCTAssertFalse(try surface(waiting).showsGroupTotals)
        XCTAssertEqual(try surface(waiting).overviewNotes, [L10n.Popover.Overview.Devices.note])
    }

    func testPrompts() {
        func price(_ effect: Int64?) -> SharedUsagePrompt {
            .price(UUID(), .init(from: nil, previousMicros: 10_000_000, proposedMicros: 12_500_000, priceEffect: effect, otherEffect: -500_000))
        }
        XCTAssertEqual(price(3_000_000).lines, [Unified.Price.detail(before: "$10.00", after: "$12.50", change: "+$2.50"),
                                                Unified.Price.split(price: "+$3.00", other: "-$0.50")])
        XCTAssertEqual(price(nil).lines.count, 1, "an unknown effect is not shown as zero")
        XCTAssertEqual(SharedUsagePrompt.loss(UUID(), through: nil).lines, [Unified.Lost.detail])
        let lines = SharedUsagePrompt.loss(UUID(), through: "2025-11-25").lines
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[1].contains("2025") && lines[1].contains("25"), lines[1])
    }

    func testStepsNeverLoseAClick() {
        let mine = state(here: true), theirs = state()
        func step(_ result: SharedUsageResult, _ operation: SharedUsageOperation, _ state: SharedUsageState,
                  before: SharedUsageState? = nil) -> SharedUsageStep {
            .init(result, for: operation, before: before ?? state, state: state)
        }
        XCTAssertEqual(step(.completed, .takeOver, mine), .finished)
        XCTAssertEqual(step(.catchingUp, .takeOver, theirs), .wait)
        XCTAssertEqual(step(.catchingUp, .takeOver, mine, before: theirs), .finished)
        // Another request held the lane: nothing changed, so ask again.
        for operation in [SharedUsageOperation.takeOver, .recount, .confirm(UUID()), .retry] {
            XCTAssertEqual(step(.catchingUp, operation, mine), .wait)
            XCTAssertEqual(SharedUsageStep(givingUpOn: operation, state: mine), .finished)
        }
        XCTAssertEqual(SharedUsageStep(givingUpOn: .takeOver, state: theirs), .failed)
        XCTAssertEqual(step(.catchingUp, .enable, state(enabled: false)), .wait)
        XCTAssertEqual(step(.catchingUp, .disable, theirs), .wait)
        XCTAssertEqual(step(.failed("cancelled"), .takeOver, theirs), .wait)
        XCTAssertEqual(step(.failed("x"), .takeOver, theirs), .failed)
        let conflict = state(.attention, .init(problem: .conflict, action: .useLocal))
        XCTAssertEqual(step(.failed("usage_authority_conflict"), .takeOver, conflict), .finished)
        let target = machine(importer: "local", .localOnly)
        XCTAssertEqual(step(.failed("usage_machine_missing"), .share(target, true), conflict), .failed)
        XCTAssertEqual(step(.catchingUp, .share(target, true), state(machines: [target])), .wait)
        XCTAssertEqual(step(.catchingUp, .share(target, false), theirs), .finished, "a withdrawal is latched")
        let question = SharedUsageState.Question(subject: "s", writer: "w", from: 0)
        XCTAssertEqual(step(.catchingUp, .answer(question, sameMachine: true), state(here: true, questions: [question])), .wait)
        XCTAssertEqual(step(.catchingUp, .answer(question, sameMachine: true), mine,
                            before: state(here: true, questions: [question])), .finished)
        let id = UUID()
        XCTAssertEqual(step(.confirmLoss(id, through: nil), .takeOver, theirs), .ask(.loss(id, through: nil)))
    }
}
