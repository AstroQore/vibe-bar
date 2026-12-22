import Foundation

public struct DeviceSyncTranscriptCoverage: Codable, Equatable, Sendable {
    public enum Mode: String, Codable, Sendable { case headAndTail, headOnly }

    public let mode: Mode
    public let headCount: Int
    public let tailCount: Int
    public let omittedCount: Int?

    public init(mode: Mode, headCount: Int, tailCount: Int, omittedCount: Int? = nil) {
        self.mode = mode
        self.headCount = headCount
        self.tailCount = tailCount
        self.omittedCount = omittedCount
    }
}

public struct DeviceSyncTranscript: Equatable, Sendable {
    public let session: DeviceSyncSessionRow
    public let messages: [SessionMessage]
    public let isExcerpt: Bool
    public let coverage: DeviceSyncTranscriptCoverage?

    public init(session: DeviceSyncSessionRow, messages: [SessionMessage], isExcerpt: Bool, coverage: DeviceSyncTranscriptCoverage? = nil) {
        self.session = session
        self.messages = messages
        self.isExcerpt = isExcerpt
        self.coverage = coverage
    }

    public func window(_ request: TranscriptWindowRequest) -> TranscriptWindow {
        let bytes = Int64(messages.reduce(0) { $0 + $1.text.utf8.count })
        return SessionIndexingBounds.window(for: request, in: messages, reachedEndOfFile: true,
                                            bytesRead: bytes, fileBytes: bytes)
    }
}

public enum DeviceSyncTranscriptResult: Equatable, Sendable {
    case available(DeviceSyncTranscript)
    case requested(peerOffline: Bool)
    case sharingDisabled
    case notFound
    case unavailable
}

enum SyncTranscript {
    static let collection = "transcript"
    static let requestCollection = "request"
    static let maxMessages = 200
    static let maxTextBytes = 96 * 1024
    static let maxPayloadBytes = SyncCollection.transcriptPayloadLimit
    static let maxMessageBytes = 8 * 1024
    static let maxToolBytes = 1024
    static let requestLifetime: Int64 = 600

    struct Key: Hashable, Sendable {
        let provider: SessionProvider
        let id: String

        var identifier: String { "body/\(provider.rawValue)/\(id)" }
    }

    struct Body: Sendable {
        let key: Key
        let active: Int64
        let messages: [SessionMessage]
        let excerpt: Bool
        let coverage: DeviceSyncTranscriptCoverage?

        var wire: SyncJSON {
            let value = SyncJSON.object(["schema": .int(1), "kind": .string("transcript"), "provider": .string(key.provider.rawValue),
                     "session_id": .string(key.id), "active_at": .int(active), "excerpt": .bool(excerpt),
                     "messages": .array(messages.map { message in
                .object(["role": .string(message.role.rawValue), "text": .string(message.text),
                         "at": message.timestamp.flatMap(SyncQuota.seconds).map(SyncJSON.int) ?? .null])
            })])
            guard let coverage else { return value }
            return value.setting("coverage", .object([
                "mode": .string(coverage.mode.rawValue), "head": .int(Int64(coverage.headCount)),
                "tail": .int(Int64(coverage.tailCount)), "omitted": coverage.omittedCount.map { .int(Int64($0)) } ?? .null
            ]))
        }

        init(key: Key, active: Int64, window: TranscriptWindow) {
            self.key = key
            self.active = active
            var clippedText = false
            let candidates = window.messages.filter { Self.allows($0.role) }
            func collect(_ candidates: some Sequence<SessionMessage>, count: Int, bytes: Int) -> [SessionMessage] {
                var remaining = bytes
                var output: [SessionMessage] = []
                for message in candidates {
                    let clean = SyncTranscript.clean(MCPSessionText.withoutThinking(message.text))
                    let text = MCPSessionText.withToolCallsShortened(clean)
                    let limit = message.role == .tool ? maxToolBytes : maxMessageBytes
                    let clipped = SyncTranscript.prefix(text, bytes: min(limit, remaining))
                    clippedText = clippedText || clipped != message.text
                    guard !clipped.isEmpty else { continue }
                    output.append(.init(seq: message.seq, role: message.role, text: clipped, timestamp: message.timestamp))
                    remaining -= clipped.utf8.count
                    if output.count >= count || remaining == 0 { break }
                }
                return output
            }
            let complete = window.totalMessageCount == window.messages.count && !window.hasMore
            var selected = collect(candidates, count: maxMessages, bytes: maxTextBytes)
            if complete && Set(selected.map(\.seq)).count < candidates.count {
                let head = collect(candidates, count: maxMessages / 2, bytes: maxTextBytes / 2)
                let lastHead = head.last?.seq ?? -1
                let tail = collect(candidates.reversed().prefix(while: { $0.seq > lastHead }),
                                   count: maxMessages / 2, bytes: maxTextBytes / 2).reversed()
                selected = head + tail
                coverage = .init(mode: .headAndTail, headCount: head.count, tailCount: tail.count,
                                 omittedCount: max(0, candidates.count - selected.count))
            } else if !complete {
                coverage = .init(mode: .headOnly, headCount: selected.count, tailCount: 0)
            } else {
                coverage = nil
            }
            messages = selected.enumerated().map {
                .init(seq: $0.offset, role: $0.element.role, text: $0.element.text, timestamp: $0.element.timestamp)
            }
            excerpt = coverage != nil || clippedText || window.isTruncated
        }

        init?(_ payload: SyncJSON, now: Int64) {
            guard payload["schema"] == .int(1), payload["kind"] == .string("transcript"),
                  let key = SyncTranscript.key(payload), let active = payload["active_at"]?.number,
                  (now - SyncSession.retainedSeconds...now + 300).contains(active),
                  let excerpt = payload["excerpt"]?.boolean, let messages = payload["messages"]?.items,
                  messages.count <= maxMessages, let size = try? payload.encoded().count, size <= maxPayloadBytes else { return nil }
            var output: [SessionMessage] = []
            var bytes = 0
            for message in messages {
                guard let role = message["role"]?.text.flatMap(SessionRole.init(rawValue:)), Self.allows(role),
                      let raw = message["text"]?.text, raw.utf8.count <= (role == .tool ? maxToolBytes : maxMessageBytes)
                else { return nil }
                bytes += raw.utf8.count
                guard bytes <= maxTextBytes else { return nil }
                let at = message["at"]?.number
                guard at.map((1...32_503_680_000).contains) ?? (message["at"] == .null) else { return nil }
                let text = SyncTranscript.prefix(SyncTranscript.clean(raw), bytes: role == .tool ? maxToolBytes : maxMessageBytes)
                output.append(.init(seq: output.count, role: role, text: text,
                                    timestamp: at.map { Date(timeIntervalSince1970: Double($0)) }))
            }
            self.key = key
            self.active = active
            self.messages = output
            self.excerpt = excerpt
            if let info = payload["coverage"] {
                guard excerpt, let mode = info["mode"]?.text.flatMap(DeviceSyncTranscriptCoverage.Mode.init(rawValue:)),
                      let first = info["head"]?.number, let last = info["tail"]?.number,
                      (0...Int64(output.count)).contains(first), (0...Int64(output.count)).contains(last),
                      first + last == output.count, mode != .headOnly || last == 0 else { return nil }
                let omitted = info["omitted"]?.number
                guard omitted.map((0...10_000_000).contains) ?? (info["omitted"] == .null),
                      (mode == .headAndTail) == (omitted != nil) else { return nil }
                coverage = .init(mode: mode, headCount: Int(first), tailCount: Int(last), omittedCount: omitted.map(Int.init))
            } else {
                coverage = nil
            }
        }

        private static func allows(_ role: SessionRole) -> Bool {
            role == .tool || role == .assistant || role == .user
        }
    }

    struct Request: Sendable {
        let nonce: String
        let device: String
        let key: Key
        let expires: Int64

        var identifier: String { "request/\(nonce)" }

        var wire: SyncJSON {
            .object(["schema": .int(1), "kind": .string("transcript_request"), "nonce": .string(nonce),
                     "device": .string(device), "provider": .string(key.provider.rawValue), "session_id": .string(key.id),
                     "expires": .int(expires)])
        }

        init(key: Key, device: String, now: Int64) {
            self.nonce = UUID().uuidString.lowercased()
            self.device = device
            self.key = key
            self.expires = now + requestLifetime
        }

        init?(_ wire: SyncJSON, now: Int64) {
            guard wire["kind"] == .string("transcript_request"), wire["schema"] == .int(1),
                  let key = SyncTranscript.key(wire), let nonce = try? wire["nonce"]?.uuid(),
                  let device = try? wire["device"]?.uuid(), let expires = wire["expires"]?.number,
                  expires > now, expires <= now + requestLifetime else { return nil }
            self.nonce = nonce
            self.device = device
            self.key = key
            self.expires = expires
        }
    }

    struct Response: Sendable {
        enum Status: String, Sendable { case available, sharingDisabled = "sharing_disabled", notFound = "not_found" }

        let nonce: String
        let recipient: String
        let status: Status
        let expires: Int64

        var identifier: String { "response/\(recipient)/\(nonce)" }

        var wire: SyncJSON {
            .object(["schema": .int(1), "kind": .string("transcript_response"), "nonce": .string(nonce),
                     "recipient": .string(recipient), "status": .string(status.rawValue), "expires": .int(expires)])
        }

        init(request: Request, recipient: String, status: Status) {
            self.nonce = request.nonce
            self.recipient = recipient
            self.status = status
            self.expires = request.expires
        }

        init?(_ wire: SyncJSON, now: Int64) {
            guard wire["kind"] == .string("transcript_response"), wire["schema"] == .int(1),
                  let nonce = try? wire["nonce"]?.uuid(), let recipient = try? wire["recipient"]?.uuid(),
                  let status = wire["status"]?.text.flatMap(Status.init(rawValue:)),
                  let expires = wire["expires"]?.number, expires > now, expires <= now + requestLifetime else { return nil }
            self.nonce = nonce
            self.recipient = recipient
            self.status = status
            self.expires = expires
        }
    }

    static func key(_ wire: SyncJSON) -> Key? {
        guard let provider = wire["provider"]?.text.flatMap(SessionProvider.init(rawValue:)),
              let id = SyncSession.sessionID(wire["session_id"]?.text) else { return nil }
        return .init(provider: provider, id: id)
    }

    private static let structuredCredential = try! NSRegularExpression(
        pattern: #"(?i)("(?:api[-_]?key|access[-_]?token|refresh[-_]?token|authorization|cookie|password|secret|private[-_]?key)"\s*:\s*)(?:"(?:\\.|[^"\\])*"|[^,}\s]+)"#
    )
    private static let standaloneCredential = try! NSRegularExpression(
        pattern: #"\b(?:gh[pousr]_[A-Za-z0-9]{12,}|github_pat_[A-Za-z0-9_]{12,}|xox[baprs]-[A-Za-z0-9-]{12,}|AKIA[A-Z0-9]{16}|AIza[A-Za-z0-9_-]{30,})\b"#
    )

    private static func clean(_ text: String) -> String {
        let cleaned = text.unicodeScalars.filter {
            (!CharacterSet.controlCharacters.contains($0) || $0 == "\n" || $0 == "\t") && $0.properties.generalCategory != .format
        }
        let original = String(String.UnicodeScalarView(cleaned))
        let pem = original.replacingOccurrences(of: #"(?s)-----BEGIN [^-]*PRIVATE KEY-----.*?(?:-----END [^-]*PRIVATE KEY-----|$)"#,
                                                with: VisibleSecretRedactor.placeholder, options: .regularExpression)
        let structured = structuredCredential.stringByReplacingMatches(in: pem,
            range: NSRange(pem.startIndex..., in: pem), withTemplate: "$1\"<redacted>\"")
        let bearer = standaloneCredential.stringByReplacingMatches(in: structured,
            range: NSRange(structured.startIndex..., in: structured), withTemplate: VisibleSecretRedactor.placeholder)
        return VisibleSecretRedactor.redact(bearer).map(ProviderDiagnosticRedactor.maskEmails(in:)) ?? ""
    }

    private static func prefix(_ text: String, bytes: Int) -> String {
        guard text.utf8.count > bytes else { return text }
        var end = text.utf8.index(text.utf8.startIndex, offsetBy: max(0, bytes))
        while end > text.utf8.startIndex, String.Index(end, within: text) == nil {
            end = text.utf8.index(before: end)
        }
        return String(text[..<end])
    }
}
