import Foundation

/// The complete public diagnostic payload. Account and event data never
/// cross this boundary. Each field count is a count of rows with that field.
public struct CursorAccountEventsDiagnostic: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable, Error {
        case disabled, inProgress, throttled, timedOut
        case noCredential, credentialReadFailed, unsupportedFormat
        case keychainDenied, keychainInteractionRequired, keychainNotFound, keychainFailed
        case decryptionFailed, httpError, transportError, decodeError, truncated, empty, events
        case legacyEndpointEmpty
    }

    public struct SourceCoverage: Codable, Equatable, Sendable {
        public enum Source: String, Codable, CaseIterable, Sendable {
            case desktop, cli, botOrCloud, unknown
        }

        public let source: Source
        public var eventCount: Int = 0
        public var fields: [String: Int] = [:]
    }

    public struct BillingItems: Codable, Equatable, Sendable {
        public let state: State
        public let httpStatus: Int?
        public let coverage: [SourceCoverage]?
        public let responseShape: CursorResponseShape?
        public let decodeFailure: CursorDecodeFailure?
        public let statistics: CursorBillingStatistics?

        init(_ diagnostic: CursorAccountEventsDiagnostic, statistics: CursorBillingStatistics? = nil) {
            state = diagnostic.state
            httpStatus = diagnostic.httpStatus
            coverage = diagnostic.coverage
            responseShape = diagnostic.responseShape
            decodeFailure = diagnostic.decodeFailure
            self.statistics = statistics
        }
    }

    public internal(set) var billingItems: BillingItems? = nil
    public let state: State
    public let httpStatus: Int?
    public let coverage: [SourceCoverage]?
    public let responseShape: CursorResponseShape?
    public let decodeFailure: CursorDecodeFailure?

    init(
        _ state: State,
        httpStatus: Int? = nil,
        coverage: [SourceCoverage]? = nil,
        responseShape: CursorResponseShape? = nil,
        decodeFailure: CursorDecodeFailure? = nil
    ) {
        self.state = state
        self.httpStatus = httpStatus
        self.coverage = coverage
        self.responseShape = responseShape
        self.decodeFailure = decodeFailure
    }
}

/// Explicit read-only account-events probe. Its fetcher never receives a
/// cost-history store or event sink.
public actor CursorAccountEventsProbe {
    private static let defaultNetworkTimeout: TimeInterval = 90
    private let networkTimeout: TimeInterval
    private var running = false
    private var lastStart: Date?
    private let auth: CursorDiagnosticAuth
    private let readToken: @Sendable () throws -> String?
    private let fetcher: CursorCostUsageFetcher

    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = Self.defaultNetworkTimeout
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
        fetcher: CursorCostUsageFetcher,
        networkTimeout: TimeInterval = CursorAccountEventsProbe.defaultNetworkTimeout
    ) {
        self.auth = auth
        self.readToken = readToken
        self.fetcher = fetcher
        self.networkTimeout = networkTimeout
    }

    /// The MCP controller passes its live settings before any private read.
    /// An accepted retry clears the denial only after claiming the probe.
    public func run(
        settings: AppSettings,
        mock: Bool,
        demo: Bool,
        retry: Bool = false,
        now: Date = Date()
    ) async -> CursorAccountEventsDiagnostic {
        guard settings.mcpServer.allowRefreshTools, settings.isCoreProviderVisible(.cursor),
              !settings.costData.privacyModeEnabled, !mock, !demo else { return .init(.disabled) }
        guard !running else { return .init(.inProgress) }
        if let lastStart, now.timeIntervalSince(lastStart) < MCPServer.forcedRefreshMinimumInterval {
            return .init(.throttled)
        }
        running = true
        lastStart = now
        defer { running = false }
        if retry { await retryKeychainAccess() }
        return await run(sourceEnabled: true, now: now)
    }

    func retryKeychainAccess() async {
        await auth.retryKeychainAccess()
    }

    func run(sourceEnabled: Bool, now: Date = Date()) async -> CursorAccountEventsDiagnostic {
        guard sourceEnabled else { return .init(.disabled) }
        guard await ExitRegionGuard.shared.evaluate(.tool(.cursor)).allowsRequest else {
            return .init(.transportError)
        }
        let token: String?
        do { token = try readToken() }
        catch { return .init(.credentialReadFailed) }
        switch await auth.resolve(token, now: now) {
        case .failure(let state):
            return .init(state)
        case .usable(let session):
            guard let header = try? session.cookieHeader() else { return .init(.noCredential) }
            let fetcher = self.fetcher
            let outcome = await AsyncTimeout.run(seconds: networkTimeout) {
                await fetcher.diagnose(
                    cookieHeader: header,
                    since: now.addingTimeInterval(-7 * 24 * 60 * 60),
                    until: now
                )
            }
            switch outcome {
            case .completed(let result): return result
            case .timedOut: return .init(.timedOut)
            }
        }
    }
}

final class CursorProbeRedirectPolicy: NSObject, URLSessionTaskDelegate {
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
