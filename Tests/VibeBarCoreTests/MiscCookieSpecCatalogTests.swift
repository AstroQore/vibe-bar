import XCTest
@testable import VibeBarCore

final class MiscCookieSpecCatalogTests: XCTestCase {
    /// The providers that authenticate with something other than a
    /// browser cookie jar: API keys, a device-login flow, AK/SK signing,
    /// or a local process probe. Listed explicitly so the coverage test
    /// below can insist every misc-page provider is classified — a new
    /// cookie provider that nobody registered in the catalog would
    /// silently drop out of the batch import.
    private let nonCookieMiscProviders: Set<ToolType> = [
        .copilot,            // GitHub device login
        .zai,                // API key
        .minimax,            // API key
        .volcengineAgentPlan, // AK/SK signed Ark API
        .vercelTokenPass,     // AI Gateway API key
        .openCodeGo,         // API key
        .kilo,               // API key / ~/.local/share/kilo/auth.json
        .kiro,               // local `kiro-cli` probe
        .openRouter,         // API key
        .deepSeek,           // API key
        .warp,               // API key
        .antigravity         // local language-server probe
    ]

    func testEveryMiscPageProviderIsClassified() {
        let cookieSourced = Set(MiscCookieSpecCatalog.allCookieSourcedTools)
        for tool in ToolType.miscPageProviders {
            XCTAssertTrue(
                cookieSourced.contains(tool) || nonCookieMiscProviders.contains(tool),
                "\(tool.rawValue) is neither in MiscCookieSpecCatalog nor listed as non-cookie. "
                    + "Register its cookieSpec in the catalog, or add it to nonCookieMiscProviders."
            )
        }
        XCTAssertTrue(
            cookieSourced.isDisjoint(with: nonCookieMiscProviders),
            "A provider cannot be both cookie-sourced and non-cookie."
        )
    }

    func testCatalogCoversExactlyTheFifteenCookieProviders() {
        XCTAssertEqual(
            MiscCookieSpecCatalog.allCookieSourcedTools,
            [
                .alibaba,
                .alibabaTokenPlan,
                .kimi,
                .cursor,
                .museAgent,
                .devin,
                .mistralVibe,
                .mimo,
                .iflytek,
                .tencentHunyuan,
                .tencentTokenPlan,
                .volcengine,
                .baiduQianfan,
                .ollama,
                .typeSafe
            ],
            "allCookieSourcedTools should follow ToolType declaration order."
        )
        XCTAssertEqual(MiscCookieSpecCatalog.allSpecs.count, 15)
    }

    /// Guards the copy-paste failure mode the catalog invites: a switch
    /// arm returning the *wrong* adapter's spec compiles fine and would
    /// silently import Cursor's cookies for Kimi.
    func testCatalogEntriesMatchTheAdapterStatics() {
        let expected: [ToolType: MiscCookieResolver.Spec] = [
            .alibaba: AlibabaQuotaAdapter.cookieSpec,
            .alibabaTokenPlan: AlibabaTokenPlanQuotaAdapter.cookieSpec,
            .baiduQianfan: BaiduQianfanQuotaAdapter.cookieSpec,
            .cursor: CursorQuotaAdapter.cookieSpec,
            .iflytek: IFlyTekQuotaAdapter.cookieSpec,
            .kimi: KimiQuotaAdapter.cookieSpec,
            .mimo: MimoQuotaAdapter.cookieSpec,
            .ollama: OllamaQuotaAdapter.cookieSpec,
            .tencentHunyuan: TencentHunyuanQuotaAdapter.cookieSpec,
            .tencentTokenPlan: TencentTokenPlanQuotaAdapter.cookieSpec,
            .volcengine: VolcengineQuotaAdapter.cookieSpec
        ]
        for (tool, adapterSpec) in expected {
            guard let catalogSpec = MiscCookieSpecCatalog.spec(for: tool) else {
                return XCTFail("No catalog spec for \(tool.rawValue)")
            }
            XCTAssertEqual(catalogSpec.tool, tool, "\(tool.rawValue) spec points at the wrong tool")
            XCTAssertEqual(catalogSpec.tool, adapterSpec.tool)
            XCTAssertEqual(catalogSpec.domains, adapterSpec.domains, "\(tool.rawValue) domains")
            XCTAssertEqual(catalogSpec.requiredNames, adapterSpec.requiredNames, "\(tool.rawValue) requiredNames")
            XCTAssertEqual(
                catalogSpec.credentialNames,
                adapterSpec.credentialNames,
                "\(tool.rawValue) credentialNames"
            )
            XCTAssertEqual(
                catalogSpec.browserCredentialSource,
                adapterSpec.browserCredentialSource,
                "\(tool.rawValue) browser credential source"
            )
        }
    }

    func testKimiUsesTheGenericChromiumLocalStorageSource() {
        let expected = BrowserCredentialSource.chromiumLocalStorageFields([
            ChromiumLocalStorageCredential(
                origin: "https://www.kimi.com",
                key: "access_token",
                syntheticCookieName: "kimi-auth",
                valueFormat: .jwt(segments: 3, minLength: 16, maxLength: 4_096)
            ),
            ChromiumLocalStorageCredential(
                origin: "https://www.kimi.com",
                key: "refresh_token",
                syntheticCookieName: "kimi-refresh",
                valueFormat: .jwt(segments: 3, minLength: 16, maxLength: 4_096)
            )
        ])
        XCTAssertEqual(KimiQuotaAdapter.cookieSpec.browserCredentialSource, expected)

        // Kimi and Devin keep their session in localStorage; the rest are jars.
        XCTAssertNotEqual(DevinLiveQuota.cookieSpec.browserCredentialSource, .cookieJar)
        for spec in MiscCookieSpecCatalog.allSpecs {
            guard spec.tool != .kimi, spec.tool != .devin else { continue }
            XCTAssertEqual(spec.browserCredentialSource, .cookieJar, spec.tool.rawValue)
        }
    }

    func testNonCookieProvidersHaveNoSpec() {
        for tool in nonCookieMiscProviders {
            XCTAssertNil(MiscCookieSpecCatalog.spec(for: tool), tool.rawValue)
            XCTAssertFalse(MiscCookieSpecCatalog.isCookieSourced(tool), tool.rawValue)
        }
        // Primary / partial-primary families carry their own credential
        // paths and must not appear in the misc cookie catalog.
        for tool in [ToolType.codex, .claude, .gemini, .grok] {
            XCTAssertNil(MiscCookieSpecCatalog.spec(for: tool), tool.rawValue)
        }
    }
}
