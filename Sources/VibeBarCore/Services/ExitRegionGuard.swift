import Foundation

/// Whether an account request may leave this Mac now.
public enum ExitRegionDecision: Equatable, Sendable {
    /// Nobody restricted this provider.
    case notGuarded
    /// Every host that can be checked is reached from an allowed country.
    case allowed
    /// A rule exists, but none of the provider's hosts can be checked. The
    /// request goes ahead; Settings says the provider is not verified.
    case unverified
    /// `country` is nil when no usable answer came back.
    case blocked(country: String?, allowed: [String])

    public var allowsRequest: Bool {
        if case .blocked = self { false } else { true }
    }

    public var quotaError: QuotaError? {
        guard case let .blocked(country, allowed) = self else { return nil }
        return .exitRegionBlocked(country: country, allowed: allowed)
    }
}

/// What one host last answered, for Settings. Held in memory only.
public struct ExitRegionHostResult: Equatable, Sendable, Identifiable {
    public enum Answer: Equatable, Sendable {
        case country(String)
        case noAnswer
        case cannotVerify
        case notChecked
    }

    public let host: String
    public let answer: Answer
    public let checkedAt: Date?

    public var id: String { host }
}

/// Checks, before a provider is contacted with an account, which country the
/// provider's own hosts see this Mac in, and refuses the request when that is
/// not on the person's list (`ExitRegionSettings`).
///
/// The check is a GET of `https://<host>/cdn-cgi/trace` with no cookie, key
/// or account in it. Of the answer only the `loc=` country is read; the
/// address in it is never stored, logged or returned. For a host that can
/// answer, anything but an allowed country refuses the request.
///
/// Limits: a trace speaks for the address family its own connection used; a
/// provider connection that is already open keeps the route it was opened on;
/// and web views and command-line tools connect from other processes, which a
/// per-process proxy rule can route differently.
public actor ExitRegionGuard {
    /// Body, status and final URL of one trace request.
    public typealias Transport = @Sendable (URL) async throws -> (Data, HTTPURLResponse)

    /// The app's one guard. It allows everything until `apply` gives it rules.
    public static let shared = ExitRegionGuard()

    public static let checkTimeoutSeconds: Double = 5
    static let passLifetime: TimeInterval = 60
    private static let maximumTraceBytes = 4096

    private struct Pass {
        let lookup: Lookup
        let generation: UInt64
    }

    private struct Lookup: Sendable {
        let country: String?
        let startedAt: Date
        /// Which answer is newer. Not the time: the clock can be set back.
        let order: UInt64
    }

    private struct Inflight {
        let id = UUID()
        let generation: UInt64
        let task: Task<Lookup, Never>
    }

    private nonisolated let state = State()
    private let transport: Transport
    private let timeout: Double
    private let now: @Sendable () -> Date
    private var passes: [String: Pass] = [:]
    private var inflight: [String: Inflight] = [:]
    private var lastLookups: [String: Lookup] = [:]
    private var lastOrder: UInt64 = 0

    public init(
        rules: ExitRegionSettings = .default,
        timeout: Double = ExitRegionGuard.checkTimeoutSeconds,
        now: @escaping @Sendable () -> Date = { Date() },
        transport: @escaping Transport = { try await ExitRegionGuard.send($0) }
    ) {
        self.transport = transport
        self.timeout = timeout
        self.now = now
        state.apply(rules)
    }

    /// Takes effect at once, so a refresh started right after an edit uses
    /// the new list.
    public nonisolated func apply(_ rules: ExitRegionSettings) { state.apply(rules) }

    /// Forgets every answer: the Mac woke up or its network changed.
    public nonisolated func invalidate() { state.invalidate() }

    public func evaluate(_ subject: ExitRegionSubject) async -> ExitRegionDecision {
        // An answer from before a network or settings change says nothing
        // about now: ask once more, then refuse.
        for _ in 0..<2 {
            let (rules, generation) = state.current
            guard let allowed = rules.allowedRegions(for: subject) else { return .notGuarded }
            let hosts = ExitRegionHosts.hosts(for: subject).filter(\.isTraceable)
            guard !hosts.isEmpty else { return .unverified }

            let lookups = await lookups(hosts, generation: generation, usingPasses: true)
            guard state.current.generation == generation else { continue }

            var refused: [Lookup] = []
            for (host, found) in zip(hosts, lookups) {
                // "Check now" may have heard something newer meanwhile.
                let last = lastLookups[host.name]
                let lookup = if let last, last.order > found.order { last } else { found }
                if lookup.country.map(allowed.contains) == true {
                    passes[host.name] = Pass(lookup: lookup, generation: generation)
                } else {
                    passes.removeValue(forKey: host.name)
                    refused.append(lookup)
                }
            }
            guard !refused.isEmpty else { return .allowed }
            return .blocked(country: refused.lazy.compactMap(\.country).first, allowed: allowed)
        }
        return .blocked(country: nil, allowed: state.current.rules.allowedRegions(for: subject) ?? [])
    }

    /// Runs `operation` only when a request about `subject` may leave.
    public nonisolated func run<Value: Sendable>(
        _ subject: ExitRegionSubject,
        refused: @Sendable (_ country: String?, _ allowed: [String]) -> Value,
        operation: @Sendable () async -> Value
    ) async -> Value {
        if case let .blocked(country, allowed) = await evaluate(subject) { return refused(country, allowed) }
        return await operation()
    }

    /// "Check now": asks every host that can answer, list or no list.
    public func check(_ hosts: [ExitRegionHost]) async -> [ExitRegionHostResult] {
        _ = await lookups(hosts.filter(\.isTraceable), generation: state.current.generation, usingPasses: false)
        return lastResults(hosts)
    }

    /// The newest answers already in memory, including those refreshes got.
    public func lastResults(_ hosts: [ExitRegionHost]) -> [ExitRegionHostResult] {
        hosts.map { host in
            guard host.isTraceable else {
                return ExitRegionHostResult(host: host.name, answer: .cannotVerify, checkedAt: nil)
            }
            guard let last = lastLookups[host.name] else {
                return ExitRegionHostResult(host: host.name, answer: .notChecked, checkedAt: nil)
            }
            return ExitRegionHostResult(
                host: host.name, answer: last.country.map { .country($0) } ?? .noAnswer, checkedAt: last.startedAt
            )
        }
    }

    // MARK: - Asking

    private func lookups(_ hosts: [ExitRegionHost], generation: UInt64, usingPasses: Bool) async -> [Lookup] {
        await withTaskGroup(of: (Int, Lookup).self) { group in
            for (index, host) in hosts.enumerated() {
                group.addTask { (index, await self.lookup(host, generation: generation, usingPasses: usingPasses)) }
            }
            var found = [Lookup?](repeating: nil, count: hosts.count)
            for await (index, lookup) in group { found[index] = lookup }
            return found.map { $0 ?? Lookup(country: nil, startedAt: .distantPast, order: 0) }
        }
    }

    private func lookup(_ host: ExitRegionHost, generation: UInt64, usingPasses: Bool) async -> Lookup {
        if usingPasses, let pass = passes[host.name], pass.generation == generation {
            let age = now().timeIntervalSince(pass.lookup.startedAt)
            // Only passes are kept, and a clock set back ends one.
            if age >= 0, age < Self.passLifetime { return pass.lookup }
        }
        if let running = inflight[host.name], running.generation == generation { return await running.task.value }

        let startedAt = now()
        lastOrder += 1
        let order = lastOrder
        let transport = transport, timeout = timeout
        let request = Inflight(generation: generation, task: Task {
            let outcome = await AsyncTimeout.run(seconds: timeout) {
                await Self.country(of: host, transport: transport)
            }
            if case let .completed(country) = outcome { return Lookup(country: country, startedAt: startedAt, order: order) }
            return Lookup(country: nil, startedAt: startedAt, order: order)
        })
        inflight[host.name] = request
        let lookup = await request.task.value
        if inflight[host.name]?.id == request.id { inflight.removeValue(forKey: host.name) }
        if order >= lastLookups[host.name]?.order ?? 0 {
            lastLookups[host.name] = lookup
            // Whoever asked, a new answer replaces the pass before it.
            passes.removeValue(forKey: host.name)
        }
        return lookup
    }

    private static func country(of host: ExitRegionHost, transport: Transport) async -> String? {
        guard let url = host.traceURL,
              let (data, response) = try? await transport(url),
              response.statusCode == 200, response.url == url
        else { return nil }
        return country(inTrace: data)
    }

    /// The `loc=` country of a trace body, and nothing else from it.
    ///
    /// The format is not documented, so anything unexpected is no answer: a
    /// body too large to be a trace, no `loc` or more than one, or a value
    /// that is no country — Cloudflare says `XX` for unknown and `T1` for Tor.
    static func country(inTrace data: Data) -> String? {
        guard data.count <= maximumTraceBytes else { return nil }
        let prefix = Data("loc=".utf8)
        let values = data.split { $0 == 0x0A || $0 == 0x0D }
            .filter { $0.starts(with: prefix) }
            .map { $0.dropFirst(prefix.count) }
        guard values.count == 1, let code = String(data: values[0], encoding: .ascii),
              ExitRegionSettings.isCountryCode(code), code != "XX"
        else { return nil }
        return code
    }

    // MARK: - Network

    /// One credential-free GET on a connection of its own.
    ///
    /// The proxy settings are left alone, as they are for the adapters
    /// (`URLSession.shared` and default or ephemeral configurations), so the
    /// request follows the same system proxy. A session per request keeps an
    /// earlier connection from answering with the route it was opened on.
    public static func send(_ url: URL) async throws -> (Data, HTTPURLResponse) {
        let session = URLSession(
            configuration: configuration(), delegate: RedirectRefusal(), delegateQueue: nil
        )
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request(url))
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }

    static func configuration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = checkTimeoutSeconds
        configuration.timeoutIntervalForResource = checkTimeoutSeconds
        return configuration
    }

    static func request(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("VibeBar", forHTTPHeaderField: "User-Agent")
        return request
    }

    final class RedirectRefusal: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }

    /// The list and a counter that changes whenever earlier answers stop
    /// counting. Behind a lock rather than the actor so an edit or a network
    /// change is in force before the caller's next line.
    private final class State: @unchecked Sendable {
        private let lock = NSLock()
        private var rules = ExitRegionSettings.default
        private var generation: UInt64 = 0

        var current: (rules: ExitRegionSettings, generation: UInt64) {
            lock.withLock { (rules, generation) }
        }

        func apply(_ rules: ExitRegionSettings) {
            lock.withLock {
                guard rules != self.rules else { return }
                self.rules = rules
                generation &+= 1
            }
        }

        func invalidate() { lock.withLock { generation &+= 1 } }
    }
}
