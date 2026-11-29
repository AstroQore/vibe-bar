import Foundation

/// Owns `~/.vibebar/quota_alert_state.json` — what quota alerts were already
/// sent — and runs the evaluator against it.
///
/// The file is small, written rarely (only when an alert fires, a window is
/// re-armed, or a first look is recorded) and not rebuildable, so it goes
/// through `LastGoodStateFile` like the other state files: a damaged file
/// reads as its `.bak`, and one with no usable backup is *unknown* — this
/// store then keeps working in memory and writes nothing over it. Losing it
/// is still mild by design: with no record, every account gets a silent
/// first look again, so the worst case is a missed alert, never a burst of
/// repeats.
///
/// An actor so evaluations are serialized and the disk work stays off the
/// main actor. `evaluate` reads the file once, on first use, and writes it
/// only when the evaluation changed the state.
public actor QuotaAlertStateStore {
    public static let maxBytes = 512 * 1024

    private var file: LastGoodStateFile
    private var state: QuotaAlertState?
    private var writesBlocked = false
    /// Successful writes so far; lets tests prove a no-change pass is free.
    public private(set) var writeCount = 0

    public init(url: URL = VibeBarLocalStore.quotaAlertStateURL) {
        self.file = LastGoodStateFile(url: url, maxBytes: Self.maxBytes)
    }

    /// Evaluate `snapshots`, persist the new state if it changed, and return
    /// the alerts to deliver.
    public func evaluate(
        snapshots: [QuotaAlertSnapshot],
        settings: QuotaAlertSettings,
        now: Date = Date(),
        maxReadingAge: TimeInterval,
        hidesSpendFigures: Bool = false
    ) -> [QuotaAlert] {
        let current = loadIfNeeded()
        let evaluation = QuotaAlertEvaluator.evaluate(
            snapshots: snapshots,
            settings: settings,
            state: current,
            now: now,
            maxReadingAge: maxReadingAge,
            hidesSpendFigures: hidesSpendFigures
        )
        state = evaluation.state
        if evaluation.stateChanged { persist(evaluation.state, now: now) }
        return evaluation.alerts
    }

    /// The state as this store holds it (loading it if needed).
    public func currentState() -> QuotaAlertState {
        loadIfNeeded()
    }

    private func loadIfNeeded() -> QuotaAlertState {
        if let state { return state }
        let read = file.read { try JSONDecoder.quotaAlertState.decode(QuotaAlertState.self, from: $0) }
        let loaded: QuotaAlertState
        switch read {
        case .missing:
            loaded = .empty
        case .loaded(let value), .recovered(let value):
            loaded = value
        case .unreadable:
            // Unknown: run with a silent first look, never write over it.
            writesBlocked = true
            loaded = .empty
        }
        state = loaded
        return loaded
    }

    private func persist(_ value: QuotaAlertState, now: Date) {
        guard !writesBlocked else { return }
        guard let data = try? JSONEncoder.quotaAlertState.encode(value) else { return }
        do {
            try FileManager.default.createDirectory(
                at: file.url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try file.write(data, now: now) {
                (try? JSONDecoder.quotaAlertState.decode(QuotaAlertState.self, from: $0)) != nil
            }
            writeCount += 1
        } catch {
            SafeLog.warn("Writing quota alert state failed: \(SafeLog.sanitize(error.localizedDescription))")
        }
    }
}

private extension JSONEncoder {
    static var quotaAlertState: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }
}

private extension JSONDecoder {
    static var quotaAlertState: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }
}
