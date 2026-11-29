import Foundation

public enum PrimaryProviderRoute: String, CaseIterable, Identifiable, Sendable {
    case openAICLI
    case openAIOAuth
    case openAIBrowserCookies
    case openAIWebViewCookies
    case claudeBrowserCookies
    case claudeWebViewCookies
    case claudeOAuth
    case claudeCLI
    case geminiBrowserCookies
    case antigravityLocalProbe
    case grokAuthJSON
    case grokBrowserCookies
    case museKeychain
    case museAgentBrowserCookies
    case devinWebSession
    case devinStatusCache
    case mistralBrowserCookies

    public var id: String { rawValue }

    public var provider: ToolType {
        switch self {
        case .openAICLI, .openAIOAuth, .openAIBrowserCookies, .openAIWebViewCookies:
            return .codex
        case .claudeBrowserCookies, .claudeWebViewCookies, .claudeOAuth, .claudeCLI:
            return .claude
        case .geminiBrowserCookies:
            return .gemini
        case .antigravityLocalProbe:
            return .antigravity
        case .grokAuthJSON, .grokBrowserCookies:
            return .grok
        case .museKeychain:
            return .muse
        case .museAgentBrowserCookies:
            return .museAgent
        case .devinWebSession, .devinStatusCache:
            return .devin
        case .mistralBrowserCookies:
            return .mistralVibe
        }
    }

    public var label: String {
        switch self {
        case .openAICLI: return L10n.Settings.Route.cli
        case .openAIOAuth: return L10n.Settings.Route.oauth
        case .openAIBrowserCookies: return L10n.Settings.Route.browserCookies
        case .openAIWebViewCookies: return L10n.Settings.Route.webViewCookies
        case .claudeBrowserCookies: return L10n.Settings.Route.browserCookies
        case .claudeWebViewCookies: return L10n.Settings.Route.webViewCookies
        case .claudeOAuth: return L10n.Settings.Route.oauth
        case .claudeCLI: return L10n.Settings.Route.cli
        case .geminiBrowserCookies: return L10n.Settings.Route.browserCookies
        case .antigravityLocalProbe: return L10n.Settings.Route.antigravityLocal
        case .grokAuthJSON: return L10n.Settings.Route.grokAuthFile
        case .grokBrowserCookies: return L10n.Settings.Route.browserCookies
        case .museKeychain: return L10n.Settings.Route.museKeychain
        case .museAgentBrowserCookies: return L10n.Settings.Route.museAgentSession
        case .devinWebSession: return L10n.Settings.Route.browserCookies
        case .devinStatusCache: return L10n.Settings.Route.devinStatusCache
        case .mistralBrowserCookies: return L10n.Settings.Route.browserCookies
        }
    }

    public static func routes(for provider: ToolType) -> [PrimaryProviderRoute] {
        allCases.filter { $0.provider == provider }
    }
}

public enum PrimaryProviderRouteHealthStatus: String, Sendable, Equatable {
    case ok
    case missing
    case blocked
    case failed

    public var isHealthy: Bool { self == .ok }
}

public struct PrimaryProviderRouteHealth: Identifiable, Sendable, Equatable {
    public let route: PrimaryProviderRoute
    public let status: PrimaryProviderRouteHealthStatus
    public let detail: String
    public let checkedAt: Date

    public var id: PrimaryProviderRoute { route }

    public init(
        route: PrimaryProviderRoute,
        status: PrimaryProviderRouteHealthStatus,
        detail: String,
        checkedAt: Date = Date()
    ) {
        self.route = route
        self.status = status
        self.detail = detail
        self.checkedAt = checkedAt
    }
}

extension PrimaryProviderRouteHealth {
    /// Whether Settings would draw the two the same: same route, status and
    /// detail, and a `checkedAt` in the same minute — the row shows the time
    /// as hours and minutes. Every probe stamps a new `checkedAt`, so plain
    /// equality would call every re-probe a change.
    public func rendersSame(as other: PrimaryProviderRouteHealth) -> Bool {
        route == other.route
            && status == other.status
            && detail == other.detail
            && Self.minute(of: checkedAt) == Self.minute(of: other.checkedAt)
    }

    public static func rendersSame(
        _ lhs: [PrimaryProviderRoute: PrimaryProviderRouteHealth],
        _ rhs: [PrimaryProviderRoute: PrimaryProviderRouteHealth]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (route, health) in lhs {
            guard let other = rhs[route], health.rendersSame(as: other) else { return false }
        }
        return true
    }

    /// Whole minutes since the epoch. Time-zone offsets in use today are
    /// whole minutes, so this changes exactly when the displayed minute does.
    private static func minute(of date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 / 60).rounded(.down))
    }
}

public enum PrimaryProviderRouteHealthChecker {
    public static func checkAll(now: Date = Date()) -> [PrimaryProviderRoute: PrimaryProviderRouteHealth] {
        check(PrimaryProviderRoute.allCases, now: now)
    }

    public static func check(
        _ routes: [PrimaryProviderRoute],
        now: Date = Date()
    ) -> [PrimaryProviderRoute: PrimaryProviderRouteHealth] {
        Dictionary(
            uniqueKeysWithValues: routes.map { route in
                (route, check(route, now: now))
            }
        )
    }

    /// Same answers, computed off the calling actor.
    ///
    /// Every route here does blocking work — Keychain round trips, credential
    /// file reads, and for AntiGravity a `/bin/ps` spawn drained
    /// synchronously — and the App re-checks routes on every refresh. None of
    /// that belongs on the main actor while the popover is drawing.
    public static func checkOffActor(
        _ routes: [PrimaryProviderRoute],
        now: Date = Date()
    ) async -> [PrimaryProviderRoute: PrimaryProviderRouteHealth] {
        await Task.detached(priority: .userInitiated) {
            check(routes, now: now)
        }.value
    }

    public static func check(_ route: PrimaryProviderRoute, now: Date = Date()) -> PrimaryProviderRouteHealth {
        switch route {
        case .openAICLI:
            return credentialHealth(route: route, now: now) {
                _ = try CodexCredentialReader.loadFromCLI()
            }
        case .openAIOAuth:
            return credentialHealth(route: route, now: now) {
                _ = try CodexCredentialReader.loadFromOAuth()
            }
        case .openAIBrowserCookies:
            return cookieHealth(
                route: route,
                result: OpenAIWebCookieStore.storageState(source: .browser),
                now: now
            )
        case .openAIWebViewCookies:
            return cookieHealth(
                route: route,
                result: OpenAIWebCookieStore.storageState(source: .webView),
                now: now
            )
        case .claudeBrowserCookies:
            return cookieHealth(
                route: route,
                result: ClaudeWebCookieStore.storageState(source: .browser),
                now: now
            )
        case .claudeWebViewCookies:
            return cookieHealth(
                route: route,
                result: ClaudeWebCookieStore.storageState(source: .webView),
                now: now
            )
        case .claudeOAuth:
            return credentialHealth(route: route, now: now) {
                _ = try ClaudeCredentialReader.loadFromOAuth()
            }
        case .claudeCLI:
            return credentialHealth(route: route, now: now) {
                _ = try ClaudeCredentialReader.loadFromCLI()
            }
        case .geminiBrowserCookies:
            return cookieHealth(
                route: route,
                result: GeminiWebCookieStore.storageState(source: .browser),
                now: now
            )
        case .antigravityLocalProbe:
            return antigravityLocalProbeHealth(route: route, now: now)
        case .grokAuthJSON:
            return grokAuthJSONHealth(route: route, now: now)
        case .grokBrowserCookies:
            return cookieHealth(
                route: route,
                result: GrokWebCookieStore.storageState(source: .browser),
                now: now
            )
        case .museKeychain:
            return museKeychainHealth(
                route: route,
                state: MuseCredentialReader.accessState(),
                now: now
            )
        case .museAgentBrowserCookies:
            let saved = MiscCookieSlotStore.hasAnySlot(for: .museAgent)
            return PrimaryProviderRouteHealth(
                route: route,
                status: saved ? .ok : .missing,
                detail: saved ? L10n.Settings.RouteHealth.savedInKeychain : L10n.Settings.RouteHealth.noSavedCookie,
                checkedAt: now
            )
        case .devinWebSession:
            let saved = MiscCookieSlotStore.hasAnySlot(for: .devin)
            return PrimaryProviderRouteHealth(
                route: route,
                status: saved ? .ok : .missing,
                detail: saved ? L10n.Settings.RouteHealth.savedInKeychain : L10n.Settings.RouteHealth.noSavedCookie,
                checkedAt: now
            )
        case .devinStatusCache:
            // The fallback when no web session is imported; a cache by design.
            let cached = DevinUserStatusCache.exists()
            return PrimaryProviderRouteHealth(
                route: route,
                status: cached ? .ok : .missing,
                detail: cached ? L10n.Settings.RouteHealth.cachedOnly : L10n.Settings.Devin.noCache,
                checkedAt: now
            )
        case .mistralBrowserCookies:
            let saved = MiscCookieSlotStore.hasAnySlot(for: .mistralVibe)
            return PrimaryProviderRouteHealth(
                route: route,
                status: saved ? .ok : .missing,
                detail: saved ? L10n.Settings.RouteHealth.savedInKeychain : L10n.Settings.RouteHealth.noSavedCookie,
                checkedAt: now
            )
        }
    }

    /// Reports whether a background refresh can read the Muse Code login,
    /// from a no-UI preflight — never from reading the secret itself.
    static func museKeychainHealth(
        route: PrimaryProviderRoute = .museKeychain,
        state: MuseCredentialReader.AccessState,
        now: Date
    ) -> PrimaryProviderRouteHealth {
        let (status, detail): (PrimaryProviderRouteHealthStatus, String)
        switch state {
        case .authorized:
            (status, detail) = (.ok, L10n.Settings.Muse.keychainAccessAllowed)
        case .needsAuthorization:
            (status, detail) = (.blocked, L10n.Quota.Muse.keychainAccessNeeded)
        case .noLogin, .missingSecret:
            (status, detail) = (.missing, L10n.Settings.Muse.noLogin)
        case .keychainUnavailable:
            (status, detail) = (.failed, L10n.Settings.RouteHealth.keychainLocked)
        }
        return PrimaryProviderRouteHealth(route: route, status: status, detail: detail, checkedAt: now)
    }

    private static func antigravityLocalProbeHealth(
        route: PrimaryProviderRoute,
        now: Date
    ) -> PrimaryProviderRouteHealth {
        let dataRoot = URL(fileURLWithPath: RealHomeDirectory.path)
            .appendingPathComponent(".gemini/antigravity")
        return antigravityLocalProbeHealth(
            route: route,
            languageServerRunning: antigravityLanguageServerIsRunning(now: now),
            cliAvailable: AntigravityCLIQuotaFetcher.resolveBinary() != nil,
            hasLocalData: FileManager.default.fileExists(atPath: dataRoot.path),
            now: now
        )
    }

    /// Separates the AntiGravity availability semantics from process and file
    /// probing so app, CLI, and stale-cache states remain testable. Cached
    /// quota may still render for continuity, but it is not reported healthy
    /// when neither the app language server nor `agy` can refresh it.
    static func antigravityLocalProbeHealth(
        route: PrimaryProviderRoute = .antigravityLocalProbe,
        languageServerRunning: Bool,
        cliAvailable: Bool = false,
        hasLocalData: Bool,
        now: Date
    ) -> PrimaryProviderRouteHealth {
        if languageServerRunning {
            return PrimaryProviderRouteHealth(
                route: route,
                status: .ok,
                detail: L10n.Settings.RouteHealth.lspRunning,
                checkedAt: now
            )
        }
        if cliAvailable {
            return PrimaryProviderRouteHealth(
                route: route,
                status: .ok,
                detail: L10n.Settings.RouteHealth.agyAvailable,
                checkedAt: now
            )
        }
        if hasLocalData {
            return PrimaryProviderRouteHealth(
                route: route,
                status: .failed,
                detail: L10n.Settings.RouteHealth.cachedOnly,
                checkedAt: now
            )
        }
        return PrimaryProviderRouteHealth(
            route: route,
            status: .missing,
            detail: L10n.Settings.RouteHealth.noAntigravityData,
            checkedAt: now
        )
    }

    private static func grokAuthJSONHealth(
        route: PrimaryProviderRoute,
        now: Date
    ) -> PrimaryProviderRouteHealth {
        do {
            let credentials = try GrokCredentialsStore.load()
            // An expired OIDC bearer with a refresh token is renewed on the
            // next fetch, so it is healthy; only one that cannot be renewed
            // is reported as expired.
            if credentials.isExpired(at: now), !credentials.canRefresh {
                return PrimaryProviderRouteHealth(
                    route: route,
                    status: .failed,
                    detail: L10n.Settings.RouteHealth.authFileExpired,
                    checkedAt: now
                )
            }
            return PrimaryProviderRouteHealth(
                route: route,
                status: .ok,
                detail: credentials.planLabel ?? L10n.Settings.RouteHealth.credentialsAvailable,
                checkedAt: now
            )
        } catch let error as QuotaError where error == .noCredential || error == .needsLogin {
            return PrimaryProviderRouteHealth(
                route: route,
                status: .missing,
                detail: L10n.Settings.RouteHealth.noAuthFile,
                checkedAt: now
            )
        } catch {
            return PrimaryProviderRouteHealth(
                route: route,
                status: .failed,
                detail: L10n.Settings.RouteHealth.authFileUnreadable,
                checkedAt: now
            )
        }
    }

    /// How long a language-server probe result is reused.
    ///
    /// The probe spawns `/bin/ps -ax`, drains its whole stdout and waits for it
    /// to exit — tens of milliseconds of blocking work for a question whose
    /// answer is "is AntiGravity open". Route health is re-checked on every
    /// refresh and on every per-provider refresh, so without a TTL a Gemini
    /// card refresh alone spawned it twice. A language server does not start
    /// and stop inside a minute of itself, and a stale "running" reading only
    /// delays the switch to the cached-data wording by that minute.
    private static let languageServerProbeTTL: TimeInterval = 60
    private static let languageServerProbeLock = NSLock()
    private nonisolated(unsafe) static var languageServerProbe: (checkedAt: Date, isRunning: Bool)?

    static func antigravityLanguageServerIsRunning(
        now: Date = Date(),
        probe: () -> Bool = probeAntigravityLanguageServer
    ) -> Bool {
        languageServerProbeLock.lock()
        let cached = languageServerProbe
        languageServerProbeLock.unlock()
        if let cached, now.timeIntervalSince(cached.checkedAt) < languageServerProbeTTL {
            return cached.isRunning
        }

        let isRunning = probe()
        languageServerProbeLock.lock()
        languageServerProbe = (now, isRunning)
        languageServerProbeLock.unlock()
        return isRunning
    }

    /// Drops the cached probe result. Test hook, and the honest thing to call
    /// if a future caller learns AntiGravity just launched.
    public static func invalidateLanguageServerProbeCache() {
        languageServerProbeLock.lock()
        languageServerProbe = nil
        languageServerProbeLock.unlock()
    }

    private static func probeAntigravityLanguageServer() -> Bool {
        guard let result = captureProcessOutput(
            executablePath: "/bin/ps",
            arguments: ["-ax", "-o", "command="]
        ), result.terminationStatus == 0 else {
            return false
        }
        return antigravityLanguageServerRunning(psOutput: result.output)
    }

    /// One `ps -o command=` line per process. Shares the quota adapter's
    /// matcher, which knows both 1.x `language_server_macos` and 2.x
    /// `…/Antigravity.app/Contents/Resources/bin/language_server`.
    static func antigravityLanguageServerRunning(psOutput: String) -> Bool {
        psOutput.split(separator: "\n").contains {
            AntigravityLanguageServerClient.matchesAntigravityProcess(lowercasedCommand: $0.lowercased())
        }
    }

    static func captureProcessOutput(
        executablePath: String,
        arguments: [String]
    ) -> (terminationStatus: Int32, output: String)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard let output = String(data: data, encoding: .utf8) else { return nil }
            return (process.terminationStatus, output)
        } catch {
            return nil
        }
    }

    private static func credentialHealth(
        route: PrimaryProviderRoute,
        now: Date,
        _ load: () throws -> Void
    ) -> PrimaryProviderRouteHealth {
        do {
            try load()
            return PrimaryProviderRouteHealth(
                route: route,
                status: .ok,
                detail: L10n.Settings.RouteHealth.credentialsAvailable,
                checkedAt: now
            )
        } catch KeychainStore.KeychainError.interactionNotAllowed {
            return PrimaryProviderRouteHealth(
                route: route,
                status: .blocked,
                detail: L10n.Settings.RouteHealth.keychainLocked,
                checkedAt: now
            )
        } catch let error as QuotaError where error == .noCredential || error == .needsLogin {
            return PrimaryProviderRouteHealth(
                route: route,
                status: .missing,
                detail: L10n.Settings.RouteHealth.noCredential,
                checkedAt: now
            )
        } catch {
            return PrimaryProviderRouteHealth(
                route: route,
                status: .failed,
                detail: L10n.Settings.RouteHealth.credentialUnreadable,
                checkedAt: now
            )
        }
    }

    private static func cookieHealth(
        route: PrimaryProviderRoute,
        result: SecureCookieHeaderStore.LoadResult,
        now: Date
    ) -> PrimaryProviderRouteHealth {
        switch result {
        case .found:
            return PrimaryProviderRouteHealth(
                route: route,
                status: .ok,
                detail: L10n.Settings.RouteHealth.savedInKeychain,
                checkedAt: now
            )
        case .missing:
            return PrimaryProviderRouteHealth(
                route: route,
                status: .missing,
                detail: L10n.Settings.RouteHealth.noSavedCookie,
                checkedAt: now
            )
        case .temporarilyUnavailable:
            return PrimaryProviderRouteHealth(
                route: route,
                status: .blocked,
                detail: L10n.Settings.RouteHealth.keychainLocked,
                checkedAt: now
            )
        case .invalid:
            return PrimaryProviderRouteHealth(
                route: route,
                status: .failed,
                detail: L10n.Settings.RouteHealth.invalidCookie,
                checkedAt: now
            )
        }
    }
}
