import Foundation

/// Decides which base URLs the model layer will send to, and builds request
/// URLs from them.
///
/// A key and a prompt go wherever this says yes, so it says yes narrowly:
/// `https` to any host the user typed, plain `http` only to this Mac's
/// loopback (a local model server), and never a URL that carries its own
/// credentials, query or fragment — those are places a pasted URL hides
/// things the user did not mean to configure.
public enum ModelEndpointURLPolicy {
    public enum Rejection: Error, Equatable, Sendable {
        case malformed
        case insecureScheme
        case embeddedCredentials
        case queryOrFragment
    }

    /// Hosts that may be reached over plain `http`.
    public static let loopbackHosts: Set<String> = ["localhost", "127.0.0.1", "::1"]

    /// The validated base URL, with any trailing slashes removed.
    public static func validatedBaseURL(_ raw: String) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard
            !trimmed.isEmpty,
            let components = URLComponents(string: trimmed),
            let scheme = components.scheme?.lowercased(),
            let host = components.host?.lowercased(),
            !host.isEmpty
        else { throw Rejection.malformed }
        guard components.user == nil, components.password == nil else {
            throw Rejection.embeddedCredentials
        }
        guard components.query == nil, components.fragment == nil else {
            throw Rejection.queryOrFragment
        }
        switch scheme {
        case "https":
            break
        case "http":
            guard isLoopback(host: host) else { throw Rejection.insecureScheme }
        default:
            throw Rejection.insecureScheme
        }
        var cleaned = components
        cleaned.scheme = scheme
        while cleaned.path.hasSuffix("/") { cleaned.path.removeLast() }
        guard let url = cleaned.url else { throw Rejection.malformed }
        return url
    }

    /// `true` for `localhost`, `127.0.0.1` and `::1` (`URLComponents` reports
    /// `[::1]` without the brackets).
    public static func isLoopback(host: String) -> Bool {
        let bare = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        return loopbackHosts.contains(bare)
    }

    /// `true` when the base URL is valid and points at this Mac. A loopback
    /// endpoint may be used without an API key.
    public static func isLoopback(baseURL raw: String) -> Bool {
        guard let url = try? validatedBaseURL(raw), let host = url.host else { return false }
        return isLoopback(host: host)
    }

    /// Appends `path` (which starts with `/`) to a validated base URL.
    public static func url(base: URL, path: String) throws -> URL {
        guard var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw Rejection.malformed
        }
        components.percentEncodedPath = components.percentEncodedPath + path
        guard let url = components.url else { throw Rejection.malformed }
        return url
    }

    /// Percent-encodes one path segment (a model id) so it cannot add path
    /// components or a query of its own.
    public static func pathSegment(_ raw: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return raw.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }
}
