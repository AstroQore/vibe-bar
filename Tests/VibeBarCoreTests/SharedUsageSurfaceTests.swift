import XCTest
@testable import VibeBarCore

final class SharedUsageSurfaceTests: XCTestCase {
    private typealias Unified = L10n.Settings.DeviceSync.Unified
    private let names = ["local": "Laptop", "peer": "Studio", "writer": "Build New"]
    private let now = Date(timeIntervalSince1970: 1_900_000_000)

    private func state(_ badge: SharedUsageState.Badge = .current, _ notice: SharedUsageState.Notice? = nil,
                       here: Bool = false, enabled: Bool = true, machines: [SharedUsageState.Machine] = [],
                       questions: [SharedUsageState.Question] = [], history: [String: SharedUsageState.History] = [:]) -> SharedUsageState {
        var state = SharedUsageState(available: true)
        state.enabled = enabled
        state.basis = enabled ? .shared : .local
        state.localDevice = "local"
        state.publisher = here ? "local" : "peer"
        state.publisherName = here ? "Laptop" : "Studio"
        state.isPublisher = here
        state.generatedAt = now.addingTimeInterval(-180)
        state.badge = badge
        state.notice = notice
        state.machines = machines
        state.questions = questions
        state.history = history
        state.incomplete = Set(history.keys)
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

    func testHiddenOutsideAGroupAndWaitsForUsageSync() throws {
        var outside = DeviceSyncPresentation()
        outside.sharedUsage = state()
        XCTAssertNil(SharedUsageSurface(outside, names: names))
        var off = member(state(.attention, .init(problem: .removed, action: .takeOver)))
        off.preferences.syncUsage = false
        let shown = try XCTUnwrap(SharedUsageSurface(off, names: names))
        XCTAssertFalse(shown.isOn)
        XCTAssertFalse(shown.showsGroupTotals)
        XCTAssertNil(shown.notice)
        XCTAssertEqual(shown.hints, [Unified.needsUsage(range: L10n.Settings.DeviceSync.Range.Usage.title)])
        XCTAssertEqual(shown.chip.label, L10n.Common.off)
    }

    func testFollowingLooksLikeOnAndOffKeepsQuiet() throws {
        var following = state()
        following.preference = .automatic
        following.following = true
        XCTAssertEqual(try surface(following), try surface(state()))
        XCTAssertTrue(try surface(following).isOn)
        XCTAssertEqual(try surface(following).countedBy(now: now), [Unified.countedBy(device: "Studio"),
            ResetCountdownFormatter.updatedAgo(from: now.addingTimeInterval(-180), now: now)].joined(separator: " · "))
        XCTAssertTrue(try surface(state(enabled: false)).hints.isEmpty, "somebody counts; no advice to start")
        var nobody = state(enabled: false)
        nobody.publisher = nil
        nobody.publisherName = nil
        XCTAssertEqual(try surface(nobody).hints, [Unified.pick])
    }

    func testAFollowerOnItsOwnCalculationSaysSo() throws {
        var behind = state(.catchingUp)
        behind.preference = .automatic
        behind.following = true
        behind.basis = .local
        behind.fallbackReason = .newerUsage
        let shown = try surface(behind)
        XCTAssertFalse(shown.showsGroupTotals)
        XCTAssertEqual(shown.overviewNotes, [L10n.Popover.Overview.Devices.note])
        XCTAssertTrue(shown.isOn)
        XCTAssertEqual(shown.countedBy(now: now), Unified.countedBy(device: "Studio"), "no time of totals that are not on show")
        XCTAssertEqual(shown.hints, [Unified.ownFigures(device: "Studio")])
        for reason in [SharedUsageState.FallbackReason.missingEvidence, .recoveryRequired] {
            behind.fallbackReason = reason
            XCTAssertEqual(try surface(behind).hints, [Unified.OwnFigures.unreadable])
        }
        behind.basis = .shared
        behind.fallbackReason = nil
        XCTAssertTrue(try surface(behind).showsGroupTotals)
        XCTAssertTrue(try surface(behind).hints.isEmpty)
        XCTAssertEqual(try surface(behind).countedBy(now: now), try surface(state()).countedBy(now: now))
    }

    func testFiguresKeepTheirOwnTime() throws {
        var newer = state()
        newer.asOf = now.addingTimeInterval(-3600)
        let shown = try surface(newer)
        let old = ResetCountdownFormatter.updatedAgo(from: now.addingTimeInterval(-3600), now: now)
        XCTAssertEqual(shown.shownAsOf, newer.asOf)
        XCTAssertTrue(try XCTUnwrap(shown.countedBy(now: now, besideFigures: true)).hasSuffix(old))
        XCTAssertFalse(try XCTUnwrap(shown.countedBy(now: now)).hasSuffix(old), "the row tells of the newest publication")
    }

    func testAKeptSurfaceFollowsTheLanguage() throws {
        let before = AppLocalization.languageOverride
        defer { AppLocalization.languageOverride = before }
        AppLocalization.languageOverride = .english
        var shared = state(.attention, .init(problem: .removed, action: .takeOver), machines: [machine(importer: "local", .sharing)],
                           history: ["s-1": .importing, "ffff-1": .missing])
        shared.publisher = "abcd-1"
        shared.publisherName = nil
        let shown = try surface(shared)
        let english = [shown.gaps.joined(), shown.publisher ?? "", shown.notice?.text ?? "", shown.overviewNotes.joined()]
        AppLocalization.languageOverride = .simplifiedChinese
        let chinese = [shown.gaps.joined(), shown.publisher ?? "", shown.notice?.text ?? "", shown.overviewNotes.joined()]
        for (one, other) in zip(english, chinese) { XCTAssertNotEqual(one, other) }
    }

    func testPublisherThatLeftIsStillNamed() throws {
        var left = state(.attention, .init(problem: .removed, action: .enable), enabled: false)
        left.publisher = nil
        left.publisherName = nil
        let shown = try XCTUnwrap(SharedUsageSurface(left, names: names, lastPublisher: .init(name: "Studio")))
        XCTAssertEqual(shown.notice?.text, Unified.removed(device: "Studio"))
        XCTAssertEqual(shown.notice?.action, .run(.enable))
        XCTAssertEqual(shown.notice?.buttonTitle, Unified.countHere)
        XCTAssertEqual(shown.chip.tone, .attention)
        XCTAssertTrue(shown.hints.isEmpty)
        XCTAssertEqual(try surface(left).notice?.text, Unified.Removed.unnamed)
    }

    func testEveryBadge() throws {
        let expected: [(SharedUsageState.Badge, String, DeviceSyncTone)] = [
            (.current, L10n.Settings.DeviceSync.State.current, .good),
            (.catchingUp, L10n.Settings.DeviceSync.State.incomplete, .active),
            (.asleep, L10n.Settings.DeviceSync.State.asleep, .quiet),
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
            (.missingEvidence, .enable, Unified.Lost.title, Unified.countHere, .run(.enable)),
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
        let retry = SharedUsageSurface.Notice(.init(.takeOver, .busy))
        XCTAssertEqual(retry.text, Unified.busy)
        XCTAssertEqual(retry.buttonTitle, L10n.Common.retryNow)
        XCTAssertEqual(retry.action, .run(.takeOver))
        let blocked = SharedUsageSurface.Notice(.init(.enable, .needsUsage))
        XCTAssertEqual(blocked.text, SharedUsageSurface.needsUsage)
        XCTAssertFalse(blocked.hasButton)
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

    func testOnlyLegalAnswersAreOffered() throws {
        func rows(_ question: SharedUsageState.Question) -> [DeviceSyncAttentionRow] {
            let shared = state(.attention, .init(problem: .decision, action: .answer), here: true,
                               machines: [machine(importer: "local", .sharing)], questions: [question])
            return DeviceSyncAttentionGroup.groups(member(shared).attentionItems, names: names).flatMap(\.rows)
        }
        var again = SharedUsageState.Question(subject: "s-1", writer: "writer", from: 1_899_000_000, kind: .confirmAgain)
        again.canAnswerDifferent = false
        let row = try XCTUnwrap(rows(again).first)
        XCTAssertEqual(row.choices.map(\.title), [Unified.Link.same])
        XCTAssertTrue(row.problem.hasPrefix(Unified.Link.reconfirm), row.problem)
        var conflict = SharedUsageState.Question(subject: "s-1", writer: "writer", from: 1_899_000_000, kind: .conflict,
                                                 keepIfSame: "digest-a", keepIfDifferent: "digest-b")
        XCTAssertEqual(rows(conflict).first?.choices.count, 2)
        XCTAssertFalse(rows(conflict).first?.problem.contains("digest") ?? true)
        conflict.canAnswerSame = false
        XCTAssertEqual(rows(conflict).first?.choices.map(\.title), [Unified.Link.different])
        conflict.canAnswerDifferent = false
        XCTAssertTrue(rows(conflict).isEmpty, "it may still settle by itself")
        let waits = try surface(state(.attention, .init(problem: .decision, action: .answer), here: true, questions: [conflict]))
        XCTAssertNil(waits.notice)
        XCTAssertEqual(waits.badge, .catchingUp)
    }

    func testAQuestionWithoutAnAnswerIsPendingOnceItLasts() throws {
        var question = SharedUsageState.Question(subject: "s-1", writer: "writer", from: 1_899_000_000, kind: .conflict)
        question.canAnswerSame = false
        question.canAnswerDifferent = false
        let machines = [machine(importer: "local", .sharing)]
        let here = state(.attention, .init(problem: .decision, action: .answer), here: true, machines: machines, questions: [question])
        var clock = SharedUsageQuestionClock()
        var found = clock.stuck(in: here, now: .seconds(5))
        XCTAssertEqual(found.stuck, [])
        XCTAssertEqual(found.next, .seconds(605), "as long as the badge puts up with a lag")
        XCTAssertEqual(clock.stuck(in: here, now: .seconds(604)).stuck, [])
        found = clock.stuck(in: here, now: .seconds(605))
        XCTAssertEqual(found.stuck, [question.id])
        XCTAssertNil(found.next)

        let text = Unified.Link.stuck(machine: "build-01", writer: "Build New")
        var presentation = member(here)
        presentation.stuckUsageQuestions = found.stuck
        let row = try XCTUnwrap(DeviceSyncAttentionGroup.groups(presentation.attentionItems, names: names).first?.rows.first)
        XCTAssertEqual(row.problem, text)
        XCTAssertTrue(row.choices.isEmpty)
        let shown = try XCTUnwrap(SharedUsageSurface(presentation, names: names))
        XCTAssertEqual(shown.badge, .attention)
        XCTAssertEqual(shown.notice?.kind, .questions(1))
        XCTAssertEqual(shown.notice?.action, .review)

        // The other Macs say it too, but it is on the counting one's list.
        presentation = member(state(.attention, .init(problem: .decision, action: .waitForOwner("peer")), machines: machines, questions: [question]))
        var elsewhere = try XCTUnwrap(SharedUsageSurface(presentation, names: names))
        XCTAssertEqual(elsewhere.badge, .catchingUp)
        XCTAssertNil(elsewhere.answerOn, "nobody can answer it")
        XCTAssertTrue(elsewhere.hints.isEmpty)
        presentation.stuckUsageQuestions = found.stuck
        elsewhere = try XCTUnwrap(SharedUsageSurface(presentation, names: names))
        XCTAssertEqual(elsewhere.hints, [text])
        XCTAssertNil(elsewhere.notice)
        XCTAssertEqual(elsewhere.chip.tone, .quiet)
        XCTAssertEqual(presentation.attentionCount, 0)

        // An answer that became possible, or a gap, starts it over.
        question.canAnswerSame = true
        XCTAssertEqual(clock.stuck(in: state(here: true, questions: [question]), now: .seconds(700)).stuck, [])
        XCTAssertEqual(clock.stuck(in: here, now: .seconds(800)).next, .seconds(1400))
    }

    func testOffListsOnlyWhatCanStillBeStopped() throws {
        let off = state(enabled: false, machines: [
            machine("a", .localOnly), machine("b", importer: "local", .sharing), machine("c", importer: "local", .withdrawn),
            machine("d", importer: "peer", .sharing), machine("f", importer: "local", .paused),
        ], history: ["b": .importing])
        let shown = try surface(off)
        XCTAssertEqual(shown.machines.map(\.id), ["b", "d", "f"])
        XCTAssertEqual(shown.machines(adding: []).map(\.id), ["b", "d", "f"])
        XCTAssertTrue(shown.machines.allSatisfy { $0.gap == nil })
        XCTAssertEqual(shown.overviewNotes, [L10n.Popover.Overview.Devices.note])
        XCTAssertTrue(try surface(state(enabled: false, machines: [machine("a", .localOnly)])).machines.isEmpty)
        let paused = machine("f", importer: "local", .paused)
        let failure = SharedUsageActivity.Failure(.stopSharing(paused), .failed)
        XCTAssertFalse(failure.isMoot(in: off, hasUsage: true), "a paused share is not withdrawn yet")
    }

    func testConsentNamesTheTimeZoneOfAFirstShare() throws {
        let before = AppLocalization.languageOverride
        defer { AppLocalization.languageOverride = before }
        AppLocalization.languageOverride = .english
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Tokyo"))
        let rows = try surface(state(machines: [machine("a", .localOnly), machine("b", importer: "local", .paused)])).machines
        XCTAssertEqual(rows[0].timeZoneNote(zone), Unified.Share.timeZone(timeZone: "Japan Standard Time"))
        XCTAssertNil(rows[1].timeZoneNote(zone), "an earlier share settled it")
    }

    func testMachines() throws {
        let rows = try surface(state(machines: [
            machine("a", .localOnly), machine("b", importer: "local", .sharing), machine("c", importer: "local", .withdrawn),
            machine("d", importer: "peer", .sharing), machine("e", importer: "peer", .withdrawn), machine("f", importer: "local", .paused),
        ], history: ["a": .importing, "b": .importing, "d": .missing])).machines
        XCTAssertEqual(rows.map(\.isShared), [false, true, false, true, false, false])
        XCTAssertEqual(rows.map(\.canChange), [true, true, true, true, false, true])
        XCTAssertEqual(rows.map(\.sharedFrom), [nil, nil, nil, "Studio", "Studio", nil])
        XCTAssertEqual(rows.map(\.needsAttention), [false, false, false, false, false, true])
        XCTAssertEqual(rows.map(\.gap), [nil, Unified.importing(device: "build-01"), nil,
                                         L10n.Popover.Overview.Devices.incomplete(device: "build-01"), nil, nil])
    }

    func testOverviewSaysWhatIsMissing() throws {
        let shown = try surface(state(machines: [machine(importer: "local", .sharing)], history: ["s-1": .importing, "peer": .unverified]))
        XCTAssertEqual(shown.overviewNotes, [L10n.Popover.Overview.Devices.unifiedNote,
            Unified.importing(device: "build-01"), L10n.Popover.Overview.Devices.incomplete(device: "Studio")])
        var waiting = state()
        waiting.generatedAt = nil
        XCTAssertFalse(try surface(waiting).showsGroupTotals)
        XCTAssertEqual(try surface(waiting).overviewNotes, [L10n.Popover.Overview.Devices.note])
    }

    func testPrompts() {
        func price(_ effect: Int64?) -> SharedUsagePrompt {
            .price(UUID(), .init(from: nil, previousMicros: 10_000_000, proposedMicros: 12_500_000, priceEffect: effect, otherEffect: -500_000))
        }
        XCTAssertEqual(price(3_000_000).lines(waitingFor: nil), [Unified.Price.detail(before: "$10.00", after: "$12.50", change: "+$2.50"),
                                                Unified.Price.split(price: "+$3.00", other: "-$0.50")])
        XCTAssertEqual(price(nil).lines(waitingFor: nil).count, 1, "an unknown effect is not shown as zero")
        XCTAssertEqual(SharedUsagePrompt.loss(UUID(), through: nil).lines(waitingFor: nil), [Unified.Lost.detail])
        let lines = SharedUsagePrompt.loss(UUID(), through: "2025-11-25").lines(waitingFor: nil)
        XCTAssertEqual(lines.count, 2)
        XCTAssertTrue(lines[1].contains("2025") && lines[1].contains("25"), lines[1])
    }

    func testPriceWithoutASplitAndWithTheSameTotal() {
        XCTAssertEqual(SharedUsagePrompt.money(1_284_200_000), "$1,284.20")
        XCTAssertEqual(SharedUsagePrompt.money(-1_284_200_000), "-$1,284.20")
        XCTAssertEqual(SharedUsagePrompt.money(0), "$0.00")
        let partial = SharedUsagePrompt.price(UUID(), .init(from: nil, previousMicros: 10_000_000, proposedMicros: 11_000_000,
            priceEffect: nil, otherEffect: 1_000_000, partial: true))
        XCTAssertEqual(partial.lines(waitingFor: "Studio").dropFirst(), [Unified.Price.waiting(device: "Studio"), Unified.Price.partial])
        let same = SharedUsagePrompt.price(UUID(), .init(from: nil, previousMicros: 1_284_200_000, proposedMicros: 1_284_200_000,
            priceEffect: 0, otherEffect: 0, dailyAmountsChanged: true))
        XCTAssertEqual(same.lines(waitingFor: nil), [Unified.Price.sameTotal(total: "$1,284.20")])
        XCTAssertEqual(same.title, Unified.Price.sameTitle)
    }

    func testARetryStaysUntilItIsMoot() {
        func moot(_ operation: SharedUsageOperation, _ reason: SharedUsageRefusal = .busy, in state: SharedUsageState,
                  hasUsage: Bool = true) -> Bool {
            SharedUsageActivity.Failure(operation, reason).isMoot(in: state, hasUsage: hasUsage)
        }
        var later = state(.catchingUp)
        later.generatedAt = now
        XCTAssertFalse(moot(.takeOver, in: later), "a newer total is not the answer to it")
        XCTAssertTrue(moot(.takeOver, in: state(here: true)))
        XCTAssertTrue(moot(.takeOver, in: state(enabled: false)))
        for operation in [SharedUsageOperation.recount, .takeOver] {
            let failure = SharedUsageActivity.Failure(operation, .failed, wasPublisher: true)
            XCTAssertFalse(failure.isMoot(in: state(.catchingUp, here: true), hasUsage: true), "it counted before, too")
            XCTAssertFalse(failure.isMoot(in: state(.attention, .init(problem: .missingEvidence, action: .takeOver), here: true),
                                          hasUsage: true))
            XCTAssertTrue(failure.isMoot(in: state(here: true), hasUsage: true))
        }
        XCTAssertFalse(moot(.enable, in: state(enabled: false)))
        XCTAssertTrue(moot(.enable, in: later))
        XCTAssertFalse(moot(.disable, in: later))
        XCTAssertFalse(moot(.retry, in: state(.failed, .init(problem: .failure("x"), action: .retry))))
        XCTAssertTrue(moot(.retry, in: later))
        let target = machine(importer: "local", .localOnly), on = machine(importer: "local", .sharing)
        XCTAssertFalse(moot(.share(target), in: state(machines: [target])))
        XCTAssertTrue(moot(.share(target), in: state(machines: [on])))
        XCTAssertFalse(moot(.stopSharing(on), in: state(machines: [on])))
        XCTAssertTrue(moot(.stopSharing(on), in: state(machines: [target])))
        let question = SharedUsageState.Question(subject: "s", writer: "w", from: 0)
        XCTAssertFalse(moot(.answer(question, sameMachine: true), in: state(here: true, questions: [question])))
        XCTAssertTrue(moot(.answer(question, sameMachine: true), in: later))
        XCTAssertFalse(moot(.enable, .needsUsage, in: later, hasUsage: false))
        XCTAssertTrue(moot(.enable, .needsUsage, in: state(enabled: false)))
    }

    func testStepsNeverLoseAClick() {
        let mine = state(here: true), theirs = state()
        func step(_ result: SharedUsageResult, _ operation: SharedUsageOperation, _ state: SharedUsageState) -> SharedUsageStep {
            .init(result, for: operation, state: state)
        }
        XCTAssertEqual(step(.completed, .takeOver, mine), .finished)
        let target = machine(importer: "local", .localOnly)
        for operation in [SharedUsageOperation.enable, .takeOver, .recount, .confirm(UUID()), .retry, .share(target)] {
            XCTAssertEqual(step(.busy, operation, mine), .refused(.busy), "not taken is never done")
        }
        XCTAssertEqual(step(.catchingUp, .takeOver, theirs), .refused(.busy))
        XCTAssertEqual(step(.catchingUp, .takeOver, mine), .finished)
        XCTAssertEqual(step(.catchingUp, .enable, theirs), .finished)
        XCTAssertEqual(step(.catchingUp, .stopSharing(target), theirs), .finished, "a withdrawal is latched")
        XCTAssertEqual(step(.catchingUp, .share(target), state(machines: [target])), .refused(.busy))
        XCTAssertEqual(step(.failed("usage_sync_disabled"), .enable, theirs), .refused(.needsUsage))
        XCTAssertEqual(step(.failed("usage_sharing_paused"), .share(target), theirs), .refused(.paused))
        XCTAssertEqual(step(.failed("x"), .takeOver, theirs), .refused(.failed))
        let conflict = state(.attention, .init(problem: .conflict, action: .useLocal))
        XCTAssertEqual(step(.failed("usage_authority_conflict"), .takeOver, conflict), .finished)
        XCTAssertEqual(step(.failed("usage_machine_missing"), .share(target), conflict), .refused(.failed))
        let question = SharedUsageState.Question(subject: "s", writer: "w", from: 0)
        XCTAssertEqual(step(.catchingUp, .answer(question, sameMachine: true), state(here: true, questions: [question])), .refused(.busy))
        XCTAssertEqual(step(.catchingUp, .answer(question, sameMachine: true), mine), .finished)
        let id = UUID()
        XCTAssertEqual(step(.confirmLoss(id, through: nil), .takeOver, theirs), .ask(.loss(id, through: nil)))
    }
}
