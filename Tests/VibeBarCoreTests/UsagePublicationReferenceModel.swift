import Foundation

/// A finite specification. No production scheduler, SQLite, crypto, or Relay.
enum UsagePublicationReferenceModel {
    enum Event: String, CaseIterable {
        case plan, prepareBatch, prepareManifest, advance, invalidate, retire, resumeAfterStorage
        case persistSigned, markAttempted, relayAccept, ack, timeoutBeforeAcceptance, timeoutAfterAcceptance
        case lateAcceptance, definite507, ambiguous507, staleGeneration, displaced
        case changeAuthority, revokePublisher, withdraw, restore, changeHandoff, reloadSamePrice, reloadChangedPrice
        case nativeUsage, remoteUsage, resetUsage, pull
        case crash, restart, failJournalWrite, failAcceptance, readerAdopt, retryVerification, disable, enable
        case otherCollection, restoreLocalWrites, beginNewTerm, rebuildOwnerMirror
    }

    enum Grant: Int, Hashable { case first, closed, restored }
    enum Phase: Int, Hashable { case planned, records, manifest, verifying, adopted, retired }
    struct Controls: Hashable {
        var authority = true
        var secondTerm = false
        var grant = Grant.first
        var changedHandoff = false
        var changedPrice = false
        var reset = false
    }
    struct Target: Hashable {
        let controls: Controls
        let input: Bool
        // Two distinct record batches and a separate manifest.
        var dayA: Int { input ? 12 : 11 }
        var batchTwo: Int { controls.grant == .closed ? 0 : (input ? 22 : 21) }

        func continues(_ previous: Target?) -> Bool {
            guard let previous else { return true }
            if input == previous.input { return controls.reset == previous.controls.reset }
            return input
        }
    }
    struct Plan: Hashable {
        let target: Target
        var phase = Phase.planned
        var confirmed = 0
    }
    struct Packet: Hashable {
        let target: Target
        let batch: Int
        var attempted = false
        var landed = false
        var timedOut = false
    }
    struct State: Hashable {
        var authority = Controls()
        var observed = Controls()
        var localClosed = false
        var running = true
        var enabled = true
        var input = false
        var ready = false
        var plan: Plan?
        var pending: Packet?
        var stopped = false
        var dayA = 10
        var batchTwo = 20
        var manifest: Target?
        var receipt = 0
        var visible: Target?
        var readerAccepted: Target?
        var accepted: Target?
        var fingerprints: Target?
        var otherPublished = false
        var journalBlocked = false
        var acceptanceBlocked = false
        var mirrorDayA = 10
        var mirrorBatchTwo = 20
        var mirrorReady = true

        var relevant: Controls {
            var controls = observed
            if localClosed && controls.grant == .first { controls.grant = .closed }
            return controls
        }
        var eligible: Bool { enabled && relevant.authority }
        var valid: Bool { eligible && plan.map { $0.target.controls == relevant && $0.phase != .retired } == true }
        var dirty: Bool { accepted?.input != input || accepted?.controls != relevant }
    }

    static func step(_ old: State, _ event: Event) -> State {
        var s = old
        if !old.running && event != .restart { return s }
        switch event {
        case .plan:
            if s.eligible && s.pending == nil && !s.stopped && s.plan == nil && s.dirty && s.mirrorReady {
                s.plan = Plan(target: .init(controls: s.relevant, input: s.input))
                s.receipt = 0
            }
        case .prepareBatch:
            if s.valid && !s.stopped && s.pending == nil, let plan = s.plan,
               plan.phase == .records && plan.confirmed < 2 && plan.confirmed == s.receipt { s.ready = true }
        case .prepareManifest:
            if s.valid && !s.stopped && s.pending == nil, let plan = s.plan,
               plan.phase == .manifest && plan.confirmed == 2 && s.receipt == 2 &&
                s.dayA == plan.target.dayA && s.batchTwo == plan.target.batchTwo { s.ready = true }
        case .advance:
            guard s.pending == nil, !s.stopped, s.valid, let plan = s.plan else { return s }
            switch plan.phase {
            case .planned: s.plan?.phase = .records
            case .records:
                if s.receipt == 2 { s.plan?.phase = .manifest }
            case .manifest:
                if s.receipt == 3 { s.plan?.phase = .verifying }
            case .verifying: break
            case .adopted: s.plan = nil
            case .retired: break
            }
            if s.plan?.phase != plan.phase || plan.confirmed != s.receipt { s.ready = false }
            s.plan?.confirmed = s.receipt
        case .invalidate:
            if let plan = s.plan, plan.phase != .adopted && plan.target.controls != s.relevant {
                s.plan?.phase = .retired
                s.ready = false
            }
        case .retire:
            if s.pending == nil && (s.plan?.phase == .retired || s.plan?.phase == .adopted) {
                s.plan = nil
                s.receipt = 0
            }
        case .resumeAfterStorage:
            if s.pending == nil { s.stopped = false }
        case .persistSigned:
            if s.ready && s.pending == nil && !s.stopped && s.valid, let plan = s.plan,
               (plan.phase == .records && plan.confirmed < 2) || plan.phase == .manifest {
                let batch = plan.phase == .manifest ? 3 : plan.confirmed + 1
                if batch > s.receipt {
                    s.pending = Packet(target: plan.target, batch: batch)
                    s.ready = false
                }
            }
        case .markAttempted:
            if s.valid && !s.stopped { s.pending?.attempted = true }
        case .relayAccept, .lateAcceptance, .timeoutAfterAcceptance:
            if let packet = s.pending, packet.attempted, !packet.landed,
               (event != .lateAcceptance || packet.timedOut) {
                s.pending?.landed = true
                if packet.batch == 1 { s.dayA = packet.target.dayA }
                if packet.batch == 2 { s.batchTwo = packet.target.batchTwo }
                if packet.batch == 3 { s.manifest = packet.target }
            }
            if event == .timeoutAfterAcceptance && s.pending?.landed == true { s.pending?.timedOut = true }
        case .ack:
            if let packet = s.pending, packet.landed, !s.journalBlocked {
                s.receipt = packet.batch
                if packet.batch == 1 { s.mirrorDayA = s.dayA }
                if packet.batch == 2 { s.mirrorBatchTwo = s.batchTwo }
                s.pending = nil
            }
        case .timeoutBeforeAcceptance, .ambiguous507:
            if s.pending?.attempted == true { s.pending?.timedOut = true }
        case .definite507:
            if let packet = s.pending, packet.attempted && !packet.landed && !packet.timedOut {
                s.pending = nil
                s.stopped = true
            }
        case .staleGeneration:
            if let packet = s.pending, packet.attempted && !packet.landed && !packet.timedOut {
                s.pending = nil
                s.plan?.phase = .retired
            }
        case .displaced:
            if s.pending?.landed == false {
                s.pending = nil
                s.plan?.phase = .retired
            }
        case .changeAuthority, .revokePublisher: s.authority.authority = false
        case .withdraw:
            if s.authority.grant == .first { s.authority.grant = .closed; s.localClosed = true }
        case .restore:
            if s.authority.grant == .closed { s.authority.grant = .restored }
        case .changeHandoff: s.authority.changedHandoff = true
        case .reloadSamePrice: break
        case .reloadChangedPrice: s.authority.changedPrice = true
        case .nativeUsage, .remoteUsage: s.input = true
        case .resetUsage: s.authority.reset = true
        case .pull:
            s.observed = s.authority
            if let manifest = s.manifest, manifest.dayA == s.dayA && manifest.batchTwo == s.batchTwo {
                s.visible = manifest
            } else { s.visible = nil }
        case .crash: s.running = false; s.ready = false
        case .restart: s.running = true
        case .failJournalWrite:
            if s.pending?.landed == true { s.journalBlocked = true }
        case .failAcceptance:
            if s.plan?.phase == .verifying { s.acceptanceBlocked = true }
        case .restoreLocalWrites:
            s.journalBlocked = false
            s.acceptanceBlocked = false
        case .beginNewTerm:
            if !s.authority.authority && !s.authority.secondTerm && s.pending == nil &&
                s.plan == nil && !s.stopped {
                s.authority.authority = true
                s.authority.secondTerm = true
                s.mirrorReady = false
            }
        case .rebuildOwnerMirror:
            if s.observed.secondTerm && s.eligible && s.pending == nil && s.plan == nil {
                s.mirrorDayA = s.dayA
                s.mirrorBatchTwo = s.batchTwo
                s.mirrorReady = true
            }
        case .readerAdopt:
            if s.valid, !s.acceptanceBlocked, let plan = s.plan,
               (plan.phase == .manifest || plan.phase == .verifying),
               s.visible == plan.target, plan.target.continues(s.readerAccepted) {
                s.readerAccepted = plan.target
            }
        case .retryVerification:
            if s.valid, !s.acceptanceBlocked, let plan = s.plan, s.pending == nil, plan.phase == .verifying, s.visible == plan.target,
               plan.target.continues(s.accepted) {
                s.readerAccepted = plan.target
                s.accepted = plan.target
                s.fingerprints = plan.target
                s.plan?.phase = .adopted
            }
        case .disable: s.enabled = false
        case .enable: s.enabled = true
        case .otherCollection: s.otherPublished = true
        }
        return s
    }

    static func safety(_ old: State, _ new: State, _ event: Event) -> String? {
        if old.pending == nil && new.pending != nil {
            if !old.valid || old.stopped || old.plan?.target.controls != old.relevant { return "S2/S3/S8" }
        }
        if let previous = old.pending, let next = new.pending {
            if previous.target != next.target || previous.batch != next.batch { return "S4" }
            if !previous.attempted && next.attempted && !old.valid { return "S3 replay" }
        }
        if old.pending?.timedOut == true && new.pending == nil && event != .ack && event != .displaced { return "unknown discarded" }
        if new.receipt > old.receipt && old.pending?.landed != true { return "S5" }
        if old.journalBlocked && event == .ack && new != old { return "S5 failed transaction" }
        if old.acceptanceBlocked && event == .retryVerification && new.accepted != old.accepted { return "S1 failed adoption" }
        if event == .rebuildOwnerMirror && old.running && old.observed.secondTerm &&
            old.eligible && old.pending == nil && old.plan == nil &&
            (!new.mirrorReady || new.mirrorDayA != old.dayA || new.mirrorBatchTwo != old.batchTwo) { return "owner mirror" }
        if new.plan?.phase == .verifying && (new.receipt != 3 || new.pending != nil) { return "S5 manifest" }
        if new.accepted != old.accepted {
            if new.accepted != old.visible || !old.valid || old.plan?.phase != .verifying { return "S1" }
            if new.accepted?.continues(old.accepted) != true { return "S6" }
        }
        if new.readerAccepted != old.readerAccepted &&
            (new.readerAccepted != old.visible || new.readerAccepted?.continues(old.readerAccepted) != true) { return "reader adoption" }
        if new.accepted != new.fingerprints { return "S9" }
        if event == .restart && !old.running && step(step(new, .crash), .restart) != new { return "S7" }
        if old.running && event == .otherCollection && !new.otherPublished { return "S10" }
        return nil
    }

    enum Terminal: Equatable { case adopted, noAuthority, manualRecovery }

    static func recover(_ initial: State) -> Terminal? {
        var s = initial
        var seen = Set<State>()
        for _ in 0..<64 {
            guard seen.insert(s).inserted else { return nil }
            let event: Event
            if !s.running { event = .restart }
            else if !s.enabled { event = .enable }
            else if s.journalBlocked || s.acceptanceBlocked { event = .restoreLocalWrites }
            else if s.observed != s.authority { event = .pull }
            else if let pending = s.pending {
                if pending.landed { event = .ack }
                else if !s.valid { return .manualRecovery }
                else if pending.attempted { event = .relayAccept }
                else { event = .markAttempted }
            } else if s.stopped { event = .resumeAfterStorage }
            else if s.plan?.phase == .adopted && !s.dirty { return .adopted }
            else if s.plan?.phase == .retired || s.plan?.phase == .adopted { event = .retire }
            else if s.plan != nil && !s.valid { event = .invalidate }
            else if !s.eligible { return .noAuthority }
            else if !s.mirrorReady { event = .rebuildOwnerMirror }
            else if !s.dirty && s.plan == nil { return .adopted }
            else {
                switch s.plan?.phase {
                case nil: event = .plan
                case .planned: event = .advance
                case .records: event = s.receipt > (s.plan?.confirmed ?? 0) ? .advance : (s.ready ? .persistSigned : .prepareBatch)
                case .manifest: event = s.receipt == 3 ? .advance : (s.ready ? .persistSigned : .prepareManifest)
                case .verifying:
                    if s.visible == s.manifest && s.plan?.target.continues(s.accepted) == false { return .manualRecovery }
                    event = s.visible == s.manifest ? .retryVerification : .pull
                case .adopted, .retired: return nil
                }
            }
            s = step(s, event)
        }
        return nil
    }
}
