import Foundation
import XCTest

/// In-memory specification for two hours, two history batches, one rewrite,
/// two sharing epochs, and at most one pending native publication. There
/// are no database, ciphertext, transport, or production transition calls.
enum LegacyForwardingReferenceModel {
    enum Event: String, CaseIterable {
        case plan, send, ack, timeoutBeforeAcceptance, timeoutAfterAcceptance
        case definite507, ambiguous507, withdraw, restore, nativeUpdate, crash, restart, pull, rewrite
    }

    enum Consent: Int, Hashable { case original, withdrawn, restored }
    enum Owner: Hashable { case none, history, native }
    enum Kind: Hashable { case history, withdrawal, repair, native }

    enum Coverage: Hashable {
        case absent, completeOld, completeNew, withdrawn
    }

    struct Plan: Hashable {
        let kind: Kind
        let epoch: Consent
        let revision: Int
        var next = 0

        var batchCount: Int { kind == .history || kind == .native ? 2 : 1 }
    }

    struct Packet: Hashable {
        let plan: Plan
        var accepted = false

        var completes: Bool { plan.next + 1 == plan.batchCount }
    }

    struct State: Hashable {
        var remoteConsent = Consent.original
        var appliedConsent = Consent.original
        var revision = 0
        var running = true
        var nativePending = false
        var nativePublished = false
        var journal: Plan?
        var outbox: Packet?
        var stagedOwner = Owner.none
        var stagedFirst: Int?
        var visibleFirst: Int?
        var visibleSecond: Int?
        var visibleEpoch: Consent?
        var coverage = Coverage.absent
        var observedCoverage = Coverage.absent
    }

    struct Step {
        var state: State
        var signed: Packet?
        var replayed: Packet?
    }

    static func transition(_ state: State, _ event: Event) -> Step? {
        var next = Step(state: state)
        switch event {
        case .withdraw:
            guard state.remoteConsent == .original else { return nil }
            next.state.remoteConsent = .withdrawn
        case .restore:
            guard state.remoteConsent == .withdrawn else { return nil }
            next.state.remoteConsent = .restored
        case .rewrite:
            guard state.revision == 0 else { return nil }
            next.state.revision = 1
        case .nativeUpdate:
            guard !state.nativePending, !state.nativePublished else { return nil }
            next.state.nativePending = true
        case .crash:
            guard state.running else { return nil }
            next.state.running = false
        case .restart:
            guard !state.running else { return nil }
            next.state.running = true
        default:
            guard state.running else { return nil }
            switch event {
            case .pull:
                next.state.appliedConsent = state.remoteConsent
                next.state.observedCoverage = state.coverage
            case .plan:
                guard state.outbox == nil, state.stagedOwner != .native else { return nil }
                next.state.journal = plan(state)
            case .send:
                if let pending = state.outbox {
                    next.replayed = pending
                } else if let journal = state.journal, canSign(journal, in: state) {
                    let packet = Packet(plan: journal)
                    next.state.outbox = packet
                    next.signed = packet
                } else {
                    return nil
                }
            case .ack, .timeoutAfterAcceptance:
                guard var pending = state.outbox else { return nil }
                if !pending.accepted {
                    accept(pending, state: &next.state)
                    pending.accepted = true
                }
                if event == .ack {
                    next.state.outbox = nil
                    if pending.completes {
                        next.state.journal = nil
                    } else {
                        var plan = pending.plan
                        plan.next += 1
                        next.state.journal = plan
                    }
                } else {
                    next.state.outbox = pending
                }
            case .timeoutBeforeAcceptance, .ambiguous507:
                guard state.outbox != nil else { return nil }
            case .definite507:
                guard let pending = state.outbox, !pending.accepted else { return nil }
                next.state.outbox = nil
                if pending.plan.kind == .history {
                    if state.stagedOwner == .history {
                        next.state.journal = Plan(kind: .repair, epoch: pending.plan.epoch, revision: state.revision)
                    } else {
                        next.state.journal = nil
                    }
                }
            default: return nil
            }
        }
        return next
    }

    private static func plan(_ state: State) -> Plan? {
        let consent = state.appliedConsent
        if state.stagedOwner == .history {
            if consent == .withdrawn {
                return Plan(kind: .withdrawal, epoch: consent, revision: state.revision)
            }
            if let journal = state.journal, journal.epoch == consent { return journal }
            return Plan(kind: .repair, epoch: consent, revision: state.revision)
        }
        if state.nativePending {
            return Plan(kind: .native, epoch: consent, revision: state.revision)
        }
        if consent == .withdrawn {
            return state.coverage == .withdrawn ? nil : Plan(kind: .withdrawal, epoch: consent, revision: state.revision)
        }
        let target: Coverage = state.revision == 0 ? .completeOld : .completeNew
        return state.coverage == target && state.visibleEpoch == consent ? nil : Plan(kind: .history, epoch: consent, revision: state.revision)
    }

    private static func canSign(_ plan: Plan, in state: State) -> Bool {
        switch plan.kind {
        case .native:
            return state.stagedOwner != .history
        case .withdrawal:
            return state.stagedOwner != .native && state.appliedConsent == .withdrawn
        case .history, .repair:
            return state.stagedOwner != .native && state.appliedConsent != .withdrawn && plan.epoch == state.appliedConsent
        }
    }

    private static func accept(_ packet: Packet, state: inout State) {
        let plan = packet.plan
        switch plan.kind {
        case .native:
            state.stagedOwner = packet.completes ? .none : .native
            if packet.completes {
                state.nativePending = false
                state.nativePublished = true
            }
        case .history:
            if packet.completes {
                state.visibleFirst = state.stagedFirst
                state.visibleSecond = 0
                state.coverage = plan.revision == 0 ? .completeOld : .completeNew
                state.visibleEpoch = plan.epoch
                state.stagedFirst = nil
                state.stagedOwner = .none
            } else {
                state.stagedFirst = plan.revision
                state.stagedOwner = .history
            }
        case .withdrawal:
            state.visibleFirst = nil
            state.visibleSecond = nil
            state.stagedFirst = nil
            state.coverage = .withdrawn
            state.visibleEpoch = nil
            state.stagedOwner = .none
        case .repair:
            state.stagedFirst = nil
            state.stagedOwner = .none
        }
    }

    static func isConsistent(_ state: State) -> Bool {
        switch state.coverage {
        case .absent, .withdrawn: return state.visibleFirst == nil && state.visibleSecond == nil
        case .completeOld: return state.visibleFirst == 0 && state.visibleSecond == 0
        case .completeNew: return state.visibleFirst == 1 && state.visibleSecond == 0
        }
    }

    static func settles(_ seed: State) -> Bool {
        var state = seed
        for _ in 0..<16 {
            if !state.running { state = transition(state, .restart)!.state }
            state = transition(state, .pull)!.state
            // Once faults stop, a pending envelope is acknowledged first,
            // before a new plan is formed from applied consent.
            if state.outbox != nil {
                state = transition(state, .ack)!.state
                continue
            }
            if state.stagedOwner != .native { state = transition(state, .plan)!.state }
            let target: Coverage
            if state.appliedConsent == .withdrawn { target = .withdrawn }
            else { target = state.revision == 0 ? .completeOld : .completeNew }
            if state.stagedOwner == .none, !state.nativePending, state.coverage == target,
               state.appliedConsent == .withdrawn || state.visibleEpoch == state.appliedConsent {
                return isConsistent(state)
            }
            guard let sent = transition(state, .send), isConsistent(sent.state),
                  let acknowledged = transition(sent.state, .ack), isConsistent(acknowledged.state) else { return false }
            state = acknowledged.state
        }
        return false
    }
}

final class LegacyForwardingReferenceModelTests: XCTestCase {
    typealias Model = LegacyForwardingReferenceModel

    func testLongForwardingModelSequencesWhenRequested() throws {
        guard let raw = ProcessInfo.processInfo.environment["VIBEBAR_FORWARDING_MODEL_LONG"],
              let steps = Int(raw), (1...1_000_000).contains(steps) else {
            throw XCTSkip("Set VIBEBAR_FORWARDING_MODEL_LONG to a step count")
        }
        var state = Model.State()
        var seed: UInt64 = 17
        for index in 0..<steps {
            if index.isMultiple(of: 50) { state = Model.State() }
            seed = seed &* 6_364_136_223_846_793_005 &+ 1
            let events = Model.Event.allCases
            let event = events[Int((seed >> 32) % UInt64(events.count))]
            if let next = Model.transition(state, event) { state = next.state }
            XCTAssertTrue(Model.isConsistent(state), "step \(index), \(event)")
            XCTAssertTrue(Model.settles(state), "step \(index), \(event)")
        }
    }

    func testExhaustiveForwardingModel() {
        let started = ContinuousClock().now
        let seed = Model.State()
        var reached = [seed]
        var predecessor: [Model.State: (Model.State, Model.Event)] = [:]
        var visited: Set<Model.State> = [seed]
        var index = 0
        var transitions = 0
        func trace(_ state: Model.State, endingWith event: Model.Event? = nil) -> String {
            var events: [String] = event.map { [$0.rawValue] } ?? []
            var cursor = state
            while let (previous, label) = predecessor[cursor] {
                events.append(label.rawValue)
                cursor = previous
            }
            return events.reversed().joined(separator: " → ")
        }
        while index < reached.count {
            let state = reached[index]
            index += 1
            guard Model.settles(state) else {
                XCTFail("Liveness: \(trace(state))")
                return
            }
            for event in Model.Event.allCases {
                guard let step = Model.transition(state, event) else { continue }
                transitions += 1
                if let signed = step.signed {
                    if signed.plan.kind == .history || signed.plan.kind == .repair {
                        guard state.appliedConsent != .withdrawn, signed.plan.epoch == state.appliedConsent else {
                            XCTFail("Consent: \(trace(state, endingWith: event))")
                            return
                        }
                    }
                    if state.stagedOwner == .native, signed.plan.kind != .native {
                        XCTFail("Native head ownership: \(trace(state, endingWith: event))")
                        return
                    }
                }
                guard Model.isConsistent(step.state) else {
                    XCTFail("Coverage: \(trace(state, endingWith: event))")
                    return
                }
                if visited.insert(step.state).inserted {
                    predecessor[step.state] = (state, event)
                    reached.append(step.state)
                }
            }
        }
        print("forwarding-model states=\(reached.count) transitions=\(transitions) elapsed=\(started.duration(to: ContinuousClock().now))")
    }
}
