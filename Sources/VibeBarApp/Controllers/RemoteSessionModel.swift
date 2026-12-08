import Foundation
import Observation
import VibeBarCore

/// A session from another device, open in the Sessions page's pane: its
/// conversation as that device shared it, asked for on open.
///
/// The other device answers a request within seconds while it is awake. The
/// pane asks once, then again every few seconds while the answer is pending
/// and the device is up, and gives up after a few rounds with a sentence
/// that says what to do; nothing here spins without end.
@MainActor
@Observable
final class RemoteSessionModel: Identifiable {
    let row: DeviceSyncSessionRow
    private(set) var state: DeviceSyncTranscriptState = .fetching
    /// Messages ready to lay out: plain text, bounded, derived once.
    private(set) var messages: [Message] = []

    struct Message: Identifiable, Equatable {
        let id: Int
        let role: SessionRole
        let text: String
        let time: Date?
    }

    @ObservationIgnored private weak var sync: DeviceSyncModel?
    @ObservationIgnored private var task: Task<Void, Never>?
    private static let rounds = 4

    var id: String { row.id }

    init(row: DeviceSyncSessionRow, sync: DeviceSyncModel?) {
        self.row = row
        self.sync = sync
    }

    var deviceName: String {
        DeviceSyncSessionChip.chip(for: row.source, filter: .all, devices: sync?.devices ?? [])?.name ?? ""
    }

    func load() {
        task?.cancel()
        state = .fetching
        let row = row
        task = Task { [weak self] in
            for round in 0..<Self.rounds {
                guard let sync = self?.sync, !Task.isCancelled else { return }
                let result = await sync.remoteTranscript(sessionID: row.summary.sessionID, device: row.deviceID,
                                                         provider: row.summary.provider, waitUpTo: .seconds(20))
                guard let self, !Task.isCancelled else { return }
                let next = DeviceSyncTranscriptState(result)
                if case let .loaded(transcript) = next {
                    let built = await Task.detached(priority: .userInitiated) { Self.build(transcript) }.value
                    guard !Task.isCancelled else { return }
                    messages = built
                }
                if next != state { state = next }
                guard next.asksAgain, round < Self.rounds - 1 else { return }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    private nonisolated static func build(_ transcript: DeviceSyncTranscript) -> [Message] {
        transcript.messages.enumerated().compactMap { index, message in
            let text = DeviceSyncRemoteText.plain(message.text)
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return Message(id: index, role: message.role, text: text, time: message.timestamp)
        }
    }
}
