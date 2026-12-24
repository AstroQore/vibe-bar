import Foundation

/// The complete public diagnostic payload. Account and event data never
/// cross this boundary. Each field count is a count of rows with that field.
public struct CursorAccountEventsDiagnostic: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable, Error {
        case disabled, noCredential, credentialReadFailed, unsupportedFormat
        case keychainDenied, keychainInteractionRequired, keychainNotFound, keychainFailed
        case decryptionFailed, httpError, transportError, decodeError, truncated, empty, events
    }

    public struct SourceCoverage: Codable, Equatable, Sendable {
        public enum Source: String, Codable, CaseIterable, Sendable {
            case desktop, cli, botOrCloud, unknown
        }

        public let source: Source
        public var eventCount: Int = 0
        public var fields: [String: Int] = [:]
    }

    public let state: State
    public let httpStatus: Int?
    public let coverage: [SourceCoverage]?

    init(_ state: State, httpStatus: Int? = nil, coverage: [SourceCoverage]? = nil) {
        self.state = state
        self.httpStatus = httpStatus
        self.coverage = coverage
    }
}

/// Explicit read-only account-events probe. Its fetcher never receives a
/// cost-history store or event sink.
public final class CursorAccountEventsProbe: Sendable {
    private let auth: CursorDiagnosticAuth
    private let readToken: @Sendable () throws -> String?
    private let fetcher: CursorCostUsageFetcher

    public convenience init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: CursorProbeRedirectPolicy(), delegateQueue: nil)
        self.init(
            auth: CursorDiagnosticAuth(),
            readToken: { try CursorAppAuthStore().storedToken() },
            fetcher: CursorCostUsageFetcher(session: session, maxPages: 20)
        )
    }

    init(
        auth: CursorDiagnosticAuth,
        readToken: @escaping @Sendable () throws -> String?,
        fetcher: CursorCostUsageFetcher
    ) {
        self.auth = auth
        self.readToken = readToken
        self.fetcher = fetcher
    }

    /// Called by an explicit retry action. The next enabled probe gets one
    /// fresh interactive attempt.
    public func retryKeychainAccess() async {
        await auth.retryKeychainAccess()
    }

    public func run(sourceEnabled: Bool, now: Date = Date()) async -> CursorAccountEventsDiagnostic {
        guard sourceEnabled else { return .init(.disabled) }
        let token: String?
        do { token = try readToken() }
        catch { return .init(.credentialReadFailed) }
        switch await auth.resolve(token, now: now) {
        case .failure(let state):
            return .init(state)
        case .usable(let session):
            guard let header = try? session.cookieHeader() else { return .init(.noCredential) }
            return await fetcher.diagnose(
                cookieHeader: header,
                since: now.addingTimeInterval(-7 * 24 * 60 * 60),
                until: now
            )
        }
    }
}

private final class CursorProbeRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
