import Foundation
import SweetCookieKit

/// A platform.openai.com login found in one Chromium profile's localStorage.
/// It lives in memory for the exchange and is never stored or logged.
struct OpenAIPlatformBrowserLogin: Sendable, Equatable {
    /// Load one browser at a time so a usable login avoids later scans.
    typealias Batch = @Sendable () throws -> [Self]

    let accessToken: String
    let activeOrganization: String?

    private static let origin = "https://" + OpenAIConsoleCredentialStore.site
    private static let tokenField = "openai-platform-access"
    private static let organizationField = "openai-platform-organization"

    /// Only `accessToken` leaves the login document. The refresh and ID
    /// tokens beside it are not taken.
    static let credentials = [
        ChromiumLocalStorageCredential(
            origin: origin, key: "oai-auth:onboard", syntheticCookieName: tokenField,
            valueFormat: .json(field: "accessToken", minLength: 16, maxLength: 16_384)
        ),
        ChromiumLocalStorageCredential(
            origin: origin, key: "oai/activeOrg", syntheticCookieName: organizationField,
            valueFormat: .json(field: nil, minLength: 5, maxLength: 128), isRequired: false
        )
    ]

    init(accessToken: String, activeOrganization: String?) {
        self.accessToken = accessToken
        self.activeOrganization = activeOrganization
    }

    init?(header: String) {
        let pairs = CookieHeaderNormalizer.pairs(from: header)
        guard let token = pairs.first(where: { $0.name == Self.tokenField })?.value,
              !token.isEmpty, token.utf8.allSatisfy({ (0x21...0x7e).contains($0) }) else { return nil }
        self.init(
            accessToken: token,
            activeOrganization: pairs.first { $0.name == Self.organizationField }
                .flatMap { OpenAIConsoleSession.validatedOrganization($0.value) }
        )
    }

    /// False when the token does not say; the exchange then decides.
    func isExpired(at now: Date) -> Bool {
        GrokOAuthTokenRefresher.jwtExpiry(accessToken).map { $0 <= now } ?? false
    }

    static func batches(
        interactive: Bool,
        order: [Browser] = BrowserCookieImportPreference.order,
        homeDirectory: URL = RealHomeDirectory.url,
        detection: BrowserDetection = BrowserDetection()
    ) -> [Batch] {
        // An uninstalled browser's leftover profile is not a sign-in. Whether
        // an installed one can be read is found out per batch, so that a
        // refusal by macOS is reported instead of looking like no profile.
        order.filter { $0.usesChromiumProfileStore && detection.isAppInstalled($0) }.map { browser in
            {
                let logins = ChromiumLocalStorageCredentialImporter.sessions(
                    credentials: credentials,
                    roots: ChromiumProfileLocator.roots(for: [browser], homeDirectories: [homeDirectory]),
                    // Not shared: a cached header would keep the token in memory.
                    cache: .init()
                ).compactMap { Self(header: $0.header) }
                // The probe is for an explicit user action only.
                if logins.isEmpty, interactive,
                   BrowserDataAccessProbe(homeDirectory: homeDirectory.path).check(browser) == .denied {
                    throw APICreditReadFailure.browserUnavailable
                }
                return logins
            }
        }
    }
}
