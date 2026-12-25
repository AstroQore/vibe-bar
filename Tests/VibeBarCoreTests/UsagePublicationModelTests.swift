import Foundation
import XCTest
@testable import VibeBarCore

final class UsagePublicationModelTests: XCTestCase {
    typealias Model = UsagePublicationReferenceModel

    func testEveryPublicationCombinationSelectsAnAction() {
        let key = UsagePublicationKey(run: .init(workspace: "workspace", device: "device", claimDigest: "claim"))
        let storage = UsagePublicationStorageStop(plan: key, batchIndex: 0, operation: .records, refusedHead: 1, reason: "507")
        let phases: [UsagePublicationPhase?] = [nil] + UsagePublicationPhase.allCases.map(Optional.some)
        let transports: [UsagePublicationTransport] = [.clear, .refusedForStorage(storage)] +
            UsagePublicationOwner.allCases.flatMap { owner in
                UsagePublicationOperation.allCases.map { .unresolved(owner, $0) }
            }
        var count = 0
        for phase in phases {
            for transport in transports {
                for eligibility in UsagePublicationEligibility.allCases {
                  for confirmed in [false, true] {
                    let action = UsagePublicationAction.select(phase: phase, transport: transport, eligibility: eligibility, triggered: false, nextBatchConfirmed: confirmed)
                    let triggered = UsagePublicationAction.select(phase: phase, transport: transport, eligibility: eligibility, triggered: true, nextBatchConfirmed: confirmed)
                    if phase == nil && transport == .clear && eligibility == .eligible {
                        XCTAssertEqual(action, .idle)
                        XCTAssertEqual(triggered, .createPlan)
                    } else {
                        XCTAssertEqual(action, triggered)
                    }
                    if case let .unresolved(.currentPlan, operation) = transport {
                        let legal = (phase == .writingRecords && operation == .records) ||
                            (phase == .manifestPending && operation == .manifest)
                        XCTAssertEqual(action == .inconsistentPending, !legal)
                    }
                    if case .refusedForStorage = transport {
                        XCTAssertTrue([UsagePublicationAction.recover, .retireRetainingStorageStop, .waitForStorageResume].contains(action))
                    }
                    if transport == .clear && eligibility == .eligible && confirmed &&
                        (phase == .writingRecords || phase == .manifestPending) {
                        XCTAssertEqual(action, .advanceConfirmed)
                    }
                    count += 2
                  }
                }
            }
        }
        XCTAssertEqual(count, 1680)
        XCTAssertEqual(UsagePublicationAction.select(phase: .retired, transport: .unresolved(.retiredPlan, .records),
            eligibility: .eligible, triggered: true), .settlePassively)
    }

    func testExhaustivePublicationReferenceModel() {
        let start = ContinuousClock.now
        let common: [Model.Event] = [.plan, .prepareBatch, .prepareManifest, .advance, .retire, .invalidate,
            .persistSigned, .markAttempted, .relayAccept, .ack, .pull, .retryVerification]
        let delivery: [Model.Event] = [.timeoutBeforeAcceptance, .timeoutAfterAcceptance, .lateAcceptance,
            .definite507, .ambiguous507, .resumeAfterStorage, .staleGeneration, .displaced]
        let crashes: [Model.Event] = [.crash, .restart, .failJournalWrite, .failAcceptance, .restoreLocalWrites]
        let profiles: [[Model.Event]] = [
            common + delivery + crashes,
            common + delivery + crashes + [.changeAuthority, .revokePublisher, .withdraw, .restore],
            common + crashes + [.disable, .enable, .nativeUsage, .otherCollection],
            common + [.nativeUsage, .remoteUsage, .resetUsage, .changeHandoff, .reloadSamePrice, .reloadChangedPrice, .otherCollection]
        ]
        var explored = 0
        var transitions = 0
        for (profile, events) in profiles.enumerated() {
            struct Node {
                let state: Model.State
                let previous: Int?
                let event: Model.Event?
            }
            let initial = Model.State()
            var queue = [Node(state: initial, previous: nil, event: nil)]
            var seen: Set<Model.State> = [initial]
            var index = 0
            func trail(_ position: Int) -> [Model.Event] {
                var result: [Model.Event] = []
                var cursor: Int? = position
                while let i = cursor {
                    if let event = queue[i].event { result.append(event) }
                    cursor = queue[i].previous
                }
                return result.reversed()
            }
            while index < queue.count {
                let state = queue[index].state
                guard Model.recover(state) != nil else {
                    return XCTFail("M\(profile + 1) stable recovery loop: \(trail(index))")
                }
                for event in events {
                    // M4 explores each kind of configuration change with
                    // advancing input. M2 keeps the full authority/consent
                    // cross-product alongside delivery and crash faults.
                    if profile == 3 {
                        let controls = state.authority
                        if (event == .changeHandoff && (controls.changedPrice || controls.reset)) ||
                            (event == .reloadChangedPrice && (controls.changedHandoff || controls.reset)) ||
                            (event == .resetUsage && (controls.changedHandoff || controls.changedPrice)) { continue }
                    }
                    let next = Model.step(state, event)
                    transitions += 1
                    if let violation = Model.safety(state, next, event) {
                        return XCTFail("M\(profile + 1) \(violation): \(trail(index) + [event])")
                    }
                    if seen.insert(next).inserted {
                        queue.append(.init(state: next, previous: index, event: event))
                        guard explored + queue.count <= 100_000 else { return XCTFail("Model exceeded 100,000 states at \(trail(index))") }
                    }
                }
                index += 1
            }
            explored += queue.count
            print("Publication model M\(profile + 1): \(queue.count) states")
        }
        print("Publication model total: \(explored) states, \(transitions) transitions, \(ContinuousClock.now - start)")
    }

    func testOrdinaryUsageProgressAndUnrelatedCollectionWhileBlocked() {
        var state = Model.State()
        for event: Model.Event in [.plan, .advance, .prepareBatch, .persistSigned, .markAttempted,
                                    .timeoutBeforeAcceptance, .nativeUsage, .otherCollection] {
            state = Model.step(state, event)
        }
        XCTAssertTrue(state.valid)
        XCTAssertTrue(state.otherPublished)
        XCTAssertEqual(Model.recover(state), .adopted)
        state = Model.step(state, .withdraw)
        XCTAssertEqual(Model.recover(state), .manualRecovery)
        XCTAssertNotNil(state.pending)
    }

    func testSeededLongPublicationSequences() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["VIBEBAR_LONG_PUBLICATION_MODEL"] == "1" else {
            throw XCTSkip("Set VIBEBAR_LONG_PUBLICATION_MODEL=1 to run long model sequences")
        }
        let seed = environment["VIBEBAR_PUBLICATION_MODEL_SEED"].flatMap(UInt64.init) ?? 0xD154
        var rng = SeededGenerator(state: seed)
        let actions = Model.Event.allCases
        func violation(_ sequence: [Model.Event]) -> String? {
            var state = Model.State()
            for event in sequence {
                let next = Model.step(state, event)
                if let problem = Model.safety(state, next, event) { return problem }
                state = next
            }
            return Model.recover(state) == nil ? "unsettled" : nil
        }
        for _ in 0..<128 {
            var sequence = (0..<2_000).map { _ in actions[Int(rng.next() % UInt64(actions.count))] }
            if let problem = violation(sequence) {
                var chunk = sequence.count / 2
                while chunk > 0 {
                    var index = 0
                    while index + chunk <= sequence.count {
                        var reduced = sequence
                        reduced.removeSubrange(index..<(index + chunk))
                        if violation(reduced) != nil { sequence = reduced } else { index += chunk }
                    }
                    chunk /= 2
                }
                return XCTFail("Seed \(seed), \(problem): \(sequence)")
            }
        }
    }
}


extension UsagePublicationModelTests {
    func testModelDrivesActionAcrossFailedCommitCrashAndNewTerm() {
        var state = Model.State()
        func apply(_ events: [Model.Event]) {
            for event in events { state = Model.step(state, event) }
        }
        func action() -> UsagePublicationAction {
            let phase: UsagePublicationPhase?
            switch state.plan?.phase {
            case .planned: phase = .planned
            case .records: phase = .writingRecords
            case .manifest: phase = .manifestPending
            case .verifying: phase = .verifying
            case .adopted: phase = .adopted
            case .retired: phase = .retired
            case nil: phase = nil
            }
            let transport: UsagePublicationTransport
            if let pending = state.pending {
                transport = .unresolved(state.plan?.phase == .retired ? .retiredPlan : .currentPlan,
                                        pending.batch == 3 ? .manifest : .records)
            } else { transport = .clear }
            let eligibility: UsagePublicationEligibility
            if !state.observed.authority { eligibility = .authorityLost }
            else if let plan = state.plan, plan.target.controls != state.relevant && plan.phase != .retired {
                eligibility = .invalidated
            }
            else if !state.mirrorReady { eligibility = .waitingEvidence }
            else { eligibility = .eligible }
            return UsagePublicationAction.select(phase: phase, transport: transport, eligibility: eligibility,
                triggered: state.dirty, nextBatchConfirmed: state.receipt > (state.plan?.confirmed ?? 0))
        }
        apply([.plan, .advance, .prepareBatch, .persistSigned, .markAttempted, .relayAccept, .failJournalWrite, .ack])
        XCTAssertNotNil(state.pending)
        XCTAssertEqual(state.receipt, 0)
        XCTAssertEqual(action(), .settleAndMayRetry)
        apply([.crash, .restart, .restoreLocalWrites, .ack, .crash, .restart])
        XCTAssertEqual(action(), .advanceConfirmed)
        apply([.advance, .prepareBatch, .persistSigned, .markAttempted, .relayAccept, .ack, .advance,
               .prepareManifest, .persistSigned, .markAttempted, .timeoutAfterAcceptance, .crash, .restart, .pull])
        XCTAssertEqual(action(), .settleAndMayRetry)
        apply([.readerAdopt, .crash, .restart])
        XCTAssertEqual(state.readerAccepted, state.plan?.target)
        XCTAssertNil(state.accepted)
        XCTAssertEqual(action(), .settleAndMayRetry)
        apply([.ack])
        XCTAssertEqual(action(), .advanceConfirmed)
        apply([.advance, .crash, .restart, .failAcceptance, .retryVerification])
        XCTAssertNil(state.accepted)
        XCTAssertEqual(action(), .verifyAdoption)
        apply([.restoreLocalWrites, .retryVerification])
        XCTAssertEqual(action(), .reclaimAdopted)
        apply([.retire, .changeAuthority, .pull, .withdraw, .beginNewTerm, .pull, .plan])
        XCTAssertNil(state.plan)
        XCTAssertEqual(action(), .waitForEvidence)
        apply([.rebuildOwnerMirror])
        XCTAssertEqual(state.mirrorBatchTwo, 21)
        XCTAssertEqual(action(), .createPlan)
        apply([.plan])
        XCTAssertEqual(state.plan?.target.batchTwo, 0)
        XCTAssertEqual(Model.recover(state), .adopted)

        state = Model.State()
        apply([.plan, .advance, .prepareBatch, .persistSigned, .withdraw, .markAttempted])
        XCTAssertEqual(state.pending?.attempted, false)
        XCTAssertEqual(action(), .retireAndSettle)

        state = Model.State()
        apply([.plan, .advance, .prepareBatch, .persistSigned, .markAttempted, .timeoutBeforeAcceptance, .withdraw])
        XCTAssertEqual(action(), .retireAndSettle)
        apply([.invalidate, .crash, .restart, .retire, .changeAuthority, .beginNewTerm, .pull])
        XCTAssertEqual(action(), .settlePassively)
        XCTAssertFalse(state.observed.secondTerm)
        apply([.lateAcceptance, .ack, .retire, .beginNewTerm, .pull, .rebuildOwnerMirror])
        XCTAssertTrue(state.observed.secondTerm)
        XCTAssertEqual(action(), .createPlan)
    }
}
