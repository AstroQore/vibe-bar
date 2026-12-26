import Foundation

/// The complete public diagnostic payload. Account and event data never
/// cross this boundary. Each field count is a count of rows with that field.
public struct CursorAccountEventsDiagnostic: Codable, Equatable, Sendable {
    public enum State: String, Codable, Sendable, Error {
        case disabled, inProgress, throttled, timedOut
        case noCredential, credentialReadFailed, unsupportedFormat
        case keychainDenied, keychainInteractionRequired, keychainNotFound, keychainFailed
        case decryptionFailed, httpError, transportError, decodeError, truncated, empty, events
        case legacyEndpointEmpty, ledgerError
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

    public internal(set) var importedEvents: Int? = nil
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

/// Both explicit operations share the auth denial latch and single-flight gate.
/// Diagnostic calls never receive a ledger.
public actor CursorAccountEventsProbe {
    public struct Backfill: Sendable {
        let ledger: UsageEventLedger
        let allowed: @Sendable () async -> Bool

        public init(ledger: UsageEventLedger, allowed: @escaping @Sendable () async -> Bool) {
            self.ledger = ledger
            self.allowed = allowed
        }
    }

    private static let defaultNetworkTimeout: TimeInterval = 90
    private let networkTimeout: TimeInterval
    private var historySpan: Int64 = 30 * 86400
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
        backfill: Backfill? = nil,
        now: Date = Date()
    ) async -> CursorAccountEventsDiagnostic {
        guard settings.mcpServer.allowRefreshTools, settings.isCoreProviderVisible(.cursor),
              !settings.costData.privacyModeEnabled, !mock, !demo else { return .init(.disabled) }
        guard !running else { return .init(.inProgress) }
        if let lastStart, now >= lastStart, now.timeIntervalSince(lastStart) < MCPServer.forcedRefreshMinimumInterval {
            return .init(.throttled)
        }
        running = true
        lastStart = now
        defer { running = false }
        if let backfill, !(await backfill.allowed()) { return .init(.disabled) }
        if retry { await retryKeychainAccess() }
        return await run(sourceEnabled: true, now: now, backfill: backfill, retentionDays: settings.costData.retentionDays)
    }

    func retryKeychainAccess() async {
        await auth.retryKeychainAccess()
    }

    func run(sourceEnabled: Bool, now: Date = Date(), backfill: Backfill? = nil, retentionDays: Int = 0) async -> CursorAccountEventsDiagnostic {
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
            if let backfill {
                guard let id = session.identity?.userID, !id.isEmpty else { return .init(.noCredential) }
                let account = PrivacyPreservingHash.fileComponent(prefix: "cursor-account-v1", rawValue: id)
                return await importHistory(backfill, account: account, header: header, now: now, retentionDays: retentionDays)
            }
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

extension CursorAccountEventsProbe {
    private func importHistory(_ target: Backfill, account: String, header: String, now: Date,
                               retentionDays: Int) async -> CursorAccountEventsDiagnostic {
        typealias State = CursorAccountEventsDiagnostic.State
        do {
            let window = try await target.ledger.cloudWindow(account: account, now: now, retentionDays: retentionDays,
                                                             span: historySpan)
            let fetcher = self.fetcher
            let outcome = await AsyncTimeout.run(seconds: networkTimeout) { () -> Result<[CursorCloudEvent], State> in
                do {
                    return .success(try await fetcher.cloudEvents(header: header, window: window, allowed: target.allowed))
                } catch let state as State { return .failure(state) }
                catch is DecodingError { return .failure(.decodeError) }
                catch is CursorDiagnosticHTTPError { return .failure(.httpError) }
                catch { return .failure(.transportError) }
            }
            switch outcome {
            case .timedOut: return .init(.timedOut)
            case .completed(.failure(let state)):
                // A dense account must be able to progress without relaxing
                // the page cap or persisting a server continuation.
                if state == .truncated { historySpan = max(60, historySpan / 2) }
                return .init(state)
            case .completed(.success(let events)):
                guard !Task.isCancelled, await target.allowed() else { return .init(.disabled) }
                let count = try await target.ledger.commitCloud(events, window: window)
                var result = CursorAccountEventsDiagnostic(events.isEmpty ? .empty : .events)
                result.importedEvents = count
                return result
            }
        } catch { return .init(.ledgerError) }
    }
}
