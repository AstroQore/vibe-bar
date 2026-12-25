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

    func get(_ url: URL, headers: [String: String]) async throws(APICreditReadFailure) -> Data {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in headers {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let (data, response): (Data, URLResponse)
        do {
            try Task.checkCancellation()
            (data, response) = try await send(request)
        } catch {
            // Errors can contain request URLs with billing identifiers.
            throw .temporarilyUnavailable
        }
        guard let http = response as? HTTPURLResponse, http.url == url else {
            throw .temporarilyUnavailable
        }
        switch http.statusCode {
        case 200: return data
        case 401: throw .sessionExpired
        case 403: throw .denied
        case 429: throw .rateLimited
        default: throw .temporarilyUnavailable
        }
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
