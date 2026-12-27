import Foundation

struct ConsoleCreditHTTP: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 15
        return URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }()

    let send: Transport

    init(send: @escaping Transport = { try await session.data(for: $0) }) {
        self.send = send
    }

    enum Provider: String { case anthropic, typeSafe, openAI, googleCloud }

    func get<Value>(
        _ url: URL, provider: Provider, headers: [String: String], referer: String? = nil, expectsHTML: Bool = false,
        parse: (Data) throws(APICreditReadFailure) -> Value
    ) async throws(APICreditReadFailure) -> Value {
        try await load(
            url, body: nil, provider: provider, headers: headers, referer: referer, expectsHTML: expectsHTML, parse: parse
        )
    }

    func post<Value>(
        _ url: URL, json body: Data, provider: Provider, headers: [String: String],
        parse: (Data) throws(APICreditReadFailure) -> Value
    ) async throws(APICreditReadFailure) -> Value {
        try await load(
            url, body: body, provider: provider, headers: headers, referer: nil, expectsHTML: false, parse: parse
        )
    }

    private func load<Value>(
        _ url: URL, body: Data?, provider: Provider, headers: [String: String], referer: String?, expectsHTML: Bool,
        parse: (Data) throws(APICreditReadFailure) -> Value
    ) async throws(APICreditReadFailure) -> Value {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = body == nil ? "GET" : "POST"
        if let body {
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        if let referer {
            BrowserRequestHeaders.applySameOriginFetch(to: &request, referer: referer)
        }
        let (data, response): (Data, URLResponse)
        do {
            try Task.checkCancellation()
            (data, response) = try await send(request)
        } catch {
            let code = (error as? URLError).map { String($0.errorCode) } ?? "none"
            SafeLog.net("Console credit failure provider=\(provider.rawValue) http=none urlError=\(code) contentType=none cfRay=false loginRedirect=false")
            throw .temporarilyUnavailable
        }
        guard let http = response as? HTTPURLResponse else {
            SafeLog.net("Console credit failure provider=\(provider.rawValue) http=none urlError=none contentType=none cfRay=false loginRedirect=false")
            throw .decodingFailed
        }

        let status = http.statusCode
        let mime = http.mimeType?.lowercased() ?? ""
        let prefix = String(decoding: data.prefix(512), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let html = mime == "text/html" || mime == "application/xhtml+xml"
            || prefix.hasPrefix("<!doctype html") || prefix.hasPrefix("<html")
        let contentType = if html { "html" }
            else if mime == "application/json" || mime.hasSuffix("+json") { "json" }
            else if mime.isEmpty { "none" }
            else { "other" }
        let cfRay = http.value(forHTTPHeaderField: "cf-ray") != nil
        let challenge = http.value(forHTTPHeaderField: "cf-mitigated")?.lowercased() == "challenge"
        let loginRedirect = (300..<400).contains(status)
            && Self.isLoginLocation(http.value(forHTTPHeaderField: "Location"), relativeTo: url)

        let accessProtection = html && (challenge || ([403, 503].contains(status) && cfRay))
        do throws(APICreditReadFailure) {
            if http.url != url { throw .decodingFailed }
            if accessProtection { throw .accessProtection(status) }
            if loginRedirect || status == 401 || (status == 200 && html && !expectsHTML)
                || (provider == .typeSafe && status == 403) { throw .sessionExpired }
            switch status {
            case 200: return try parse(data)
            case 403: throw .denied
            case 429: throw .rateLimited
            default: throw .httpStatus(status)
            }
        } catch {
            SafeLog.net("Console credit failure provider=\(provider.rawValue) http=\(status) urlError=none contentType=\(contentType) cfRay=\(cfRay) loginRedirect=\(loginRedirect) accessProtection=\(accessProtection)")
            throw error
        }
    }

    private static func isLoginLocation(_ location: String?, relativeTo url: URL) -> Bool {
        guard let location, let target = URL(string: location, relativeTo: url)?.absoluteURL else { return false }
        let signInLabels: Set<String> = ["login", "sign-in", "signin", "sign_in", "auth", "authenticate", "oauth", "oauth2", "sso", "authorize"]
        return target.path.lowercased().split(separator: "/").contains { signInLabels.contains(String($0)) }
            || target.host?.lowercased() == "accounts.google.com"
            || target.host?.lowercased().split(separator: ".").first.map { signInLabels.contains(String($0)) } == true
    }

    private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
        func urlSession(
            _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
        ) {
            completionHandler(nil)
        }
    }
}
