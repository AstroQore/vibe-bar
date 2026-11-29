import XCTest
@testable import VibeBarCore

final class PrimaryProviderRouteHealthTests: XCTestCase {
    func testRoutesCoverDedicatedGoogleAndGrokProviders() {
        XCTAssertEqual(
            PrimaryProviderRoute.routes(for: .gemini),
            [.geminiBrowserCookies]
        )
        XCTAssertEqual(
            PrimaryProviderRoute.routes(for: .antigravity),
            [.antigravityLocalProbe]
        )
        XCTAssertEqual(
            PrimaryProviderRoute.routes(for: .grok),
            [.grokAuthJSON, .grokBrowserCookies]
        )
    }

    /// Muse Code's one route is the CLI's Keychain item, and its health comes
    /// from a no-UI preflight: the state that matters most is "exists, but
    /// macOS has not let Vibe Bar read it yet", which is not a missing login.
    func testMuseKeychainHealthSeparatesPermissionFromLogin() {
        XCTAssertEqual(PrimaryProviderRoute.routes(for: .muse), [.museKeychain])
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func status(_ state: MuseCredentialReader.AccessState) -> PrimaryProviderRouteHealthStatus {
            PrimaryProviderRouteHealthChecker.museKeychainHealth(state: state, now: now).status
        }
        XCTAssertEqual(status(.authorized), .ok)
        XCTAssertEqual(status(.needsAuthorization), .blocked)
        XCTAssertEqual(status(.noLogin), .missing)
        XCTAssertEqual(status(.missingSecret), .missing)
        XCTAssertEqual(status(.keychainUnavailable), .failed)
    }

    func testProcessOutputDrainsLargeStdoutBeforeWaiting() throws {
        let result = try XCTUnwrap(
            PrimaryProviderRouteHealthChecker.captureProcessOutput(
                executablePath: "/usr/bin/awk",
                arguments: [
                    #"BEGIN { for (i = 0; i < 20000; i++) print "antigravity language_server_macos" }"#
                ]
            )
        )

        XCTAssertEqual(result.terminationStatus, 0)
        XCTAssertTrue(result.output.contains("antigravity language_server_macos"))
    }

    func testAntigravityCachedDataIsMarkedStaleWithoutLiveSource() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let health = PrimaryProviderRouteHealthChecker.antigravityLocalProbeHealth(
            languageServerRunning: false,
            hasLocalData: true,
            now: now
        )

        XCTAssertEqual(health.status, .failed)
        XCTAssertEqual(health.detail, "Cached data only; live quota unavailable")
        XCTAssertEqual(health.checkedAt, now)
    }

    func testAntigravityCLIAvailabilityKeepsLiveRouteHealthy() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let health = PrimaryProviderRouteHealthChecker.antigravityLocalProbeHealth(
            languageServerRunning: false,
            cliAvailable: true,
            hasLocalData: true,
            now: now
        )

        XCTAssertEqual(health.status, .ok)
        XCTAssertEqual(health.detail, "agy CLI available")
    }

    func testAntigravityWithoutLSPOrLocalDataNeedsSetup() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let health = PrimaryProviderRouteHealthChecker.antigravityLocalProbeHealth(
            languageServerRunning: false,
            hasLocalData: false,
            now: now
        )

        XCTAssertEqual(health.status, .missing)
        XCTAssertEqual(health.detail, "No local Antigravity data")
    }

    /// The probe spawns `/bin/ps` and blocks until it exits, and route health is
    /// re-checked on every refresh — including per provider, so refreshing the
    /// Gemini card alone used to spawn it twice. Inside the TTL the answer is
    /// reused; past it, and after an explicit invalidation, it is re-probed.
    func testLanguageServerProbeIsCachedForItsTTL() {
        PrimaryProviderRouteHealthChecker.invalidateLanguageServerProbeCache()
        defer { PrimaryProviderRouteHealthChecker.invalidateLanguageServerProbeCache() }

        var probes = 0
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let probe: () -> Bool = {
            probes += 1
            return true
        }

        XCTAssertTrue(PrimaryProviderRouteHealthChecker.antigravityLanguageServerIsRunning(
            now: start,
            probe: probe
        ))
        XCTAssertTrue(PrimaryProviderRouteHealthChecker.antigravityLanguageServerIsRunning(
            now: start.addingTimeInterval(30),
            probe: probe
        ))
        XCTAssertEqual(probes, 1)

        XCTAssertTrue(PrimaryProviderRouteHealthChecker.antigravityLanguageServerIsRunning(
            now: start.addingTimeInterval(61),
            probe: probe
        ))
        XCTAssertEqual(probes, 2)

        PrimaryProviderRouteHealthChecker.invalidateLanguageServerProbeCache()
        XCTAssertTrue(PrimaryProviderRouteHealthChecker.antigravityLanguageServerIsRunning(
            now: start.addingTimeInterval(61),
            probe: probe
        ))
        XCTAssertEqual(probes, 3)
    }

    /// A re-probe stamps a new `checkedAt`; it is only worth publishing when
    /// Settings would draw something different — the status, the detail, or
    /// the hour-and-minute it prints.
    func testRendersSameIgnoresARecheckWithinTheSameMinute() {
        let minute = Date(timeIntervalSince1970: 1_700_000_040)
        func health(
            _ status: PrimaryProviderRouteHealthStatus = .ok,
            detail: String = "Signed in",
            at offset: TimeInterval
        ) -> PrimaryProviderRouteHealth {
            PrimaryProviderRouteHealth(route: .grokAuthJSON, status: status, detail: detail, checkedAt: minute.addingTimeInterval(offset))
        }
        let live = health(at: 1)
        XCTAssertTrue(live.rendersSame(as: health(at: 58)))
        XCTAssertFalse(live.rendersSame(as: health(at: 61)), "the printed minute moved")
        XCTAssertFalse(live.rendersSame(as: health(.missing, at: 2)))
        XCTAssertFalse(live.rendersSame(as: health(detail: "Expired", at: 2)))

        let map: [PrimaryProviderRoute: PrimaryProviderRouteHealth] = [.grokAuthJSON: live]
        XCTAssertTrue(PrimaryProviderRouteHealth.rendersSame(map, [.grokAuthJSON: health(at: 30)]))
        XCTAssertFalse(PrimaryProviderRouteHealth.rendersSame(map, [:]))
        XCTAssertFalse(PrimaryProviderRouteHealth.rendersSame(map, [
            .grokAuthJSON: health(at: 30),
            .grokBrowserCookies: PrimaryProviderRouteHealth(route: .grokBrowserCookies, status: .ok, detail: "", checkedAt: minute),
        ]))
    }

    func testAntigravityLanguageServerProbeMatchesOneAndTwoXProcessLines() {
        let v1 = "/Applications/Antigravity.app/Contents/Resources/app/extensions/antigravity/bin/language_server_macos_arm --csrf_token synthetic"
        let v2 = "/Applications/Antigravity.app/Contents/Resources/bin/language_server --app_data_dir antigravity --random_port"
        XCTAssertTrue(PrimaryProviderRouteHealthChecker.antigravityLanguageServerRunning(psOutput: "/sbin/launchd\n" + v1 + "\n"))
        XCTAssertTrue(PrimaryProviderRouteHealthChecker.antigravityLanguageServerRunning(psOutput: "/sbin/launchd\n" + v2 + "\n"))
        // Another vendor's language server beside an unrelated Antigravity line is not a match.
        XCTAssertFalse(PrimaryProviderRouteHealthChecker.antigravityLanguageServerRunning(
            psOutput: "/usr/local/bin/language_server --stdio\n/Applications/Antigravity.app/Contents/MacOS/Antigravity\n"))
        XCTAssertFalse(PrimaryProviderRouteHealthChecker.antigravityLanguageServerRunning(psOutput: ""))
    }
}
