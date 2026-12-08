import Foundation

public struct DeviceSyncTranscript: Equatable, Sendable {
    public let session: DeviceSyncSessionRow
    public let messages: [SessionMessage]
    public let isExcerpt: Bool

    public init(session: DeviceSyncSessionRow, messages: [SessionMessage], isExcerpt: Bool) {
        self.session = session
        self.messages = messages
        self.isExcerpt = isExcerpt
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
    static let maxPayloadBytes = 640 * 1024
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

        var wire: SyncJSON {
            .object(["schema": .int(1), "kind": .string("transcript"), "provider": .string(key.provider.rawValue),
                     "session_id": .string(key.id), "active_at": .int(active), "excerpt": .bool(excerpt),
                     "messages": .array(messages.map { message in
                .object(["role": .string(message.role.rawValue), "text": .string(message.text),
                         "at": message.timestamp.flatMap(SyncQuota.seconds).map(SyncJSON.int) ?? .null])
            })])
        }

        init(key: Key, active: Int64, window: TranscriptWindow) {
            self.key = key
            self.active = active
            var bytes = 0
            var excerpt = window.hasMore || window.isTruncated
            var messages: [SessionMessage] = []
            for message in window.messages {
                guard Self.allows(message.role) else { continue }
                let clean = SyncTranscript.clean(MCPSessionText.withoutThinking(message.text))
                let text = MCPSessionText.withToolCallsShortened(clean)
                if text != clean { excerpt = true }
                let limit = message.role == .tool ? maxToolBytes : maxMessageBytes
                let clipped = SyncTranscript.prefix(text, bytes: min(limit, maxTextBytes - bytes))
                if clipped != text { excerpt = true }
                if !clipped.isEmpty {
                    messages.append(.init(seq: messages.count, role: message.role, text: clipped, timestamp: message.timestamp))
                    bytes += clipped.utf8.count
                }
                if bytes >= maxTextBytes || messages.count == maxMessages { excerpt = true; break }
            }
            self.messages = messages
            self.excerpt = excerpt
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
