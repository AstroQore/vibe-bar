import Foundation

/// Request minimisation for the model applications: every piece of text an
/// application puts in a `DecisionRequest` goes through here first.
///
/// Credential-shaped values (`VisibleSecretRedactor`), email addresses
/// (`EmailMasker`) and long opaque runs (`SafeLog.sanitize`) are masked,
/// whitespace is collapsed, and the result is cut to `limit` characters. The
/// home directory is always written as `~` and any other user's name as
/// `<user>`, so a path says where in a tree something is without saying
/// whose tree it is.
public enum InsightText {
    public enum Keep: Sendable {
        /// The beginning of the text (titles, descriptions).
        case head
        /// The end of the text (the last thing an agent said).
        case tail
    }

    /// Placeholder for the user name of a home directory that is not this
    /// user's.
    public static let otherUserPlaceholder = "<user>"

    /// Masks, collapses and cuts `raw` for a model request. Home paths are
    /// always rewritten (`redactingHomePaths`): the user's own home becomes
    /// `~`, anyone else's user name becomes `<user>`. `home` defaults to
    /// the real home (`RealHomeDirectory`); only tests pass another.
    public static func excerpt(
        _ raw: String?,
        limit: Int,
        keep: Keep = .head,
        home: String = RealHomeDirectory.path
    ) -> String? {
        guard var text = raw, limit > 0 else { return nil }
        text = redactingHomePaths(text, home: home)
        text = VisibleSecretRedactor.redact(text) ?? text
        text = ProviderDiagnosticRedactor.maskEmails(in: text)
        text = SafeLog.sanitize(text)
        text = collapseWhitespace(text)
        guard !text.isEmpty else { return nil }
        guard text.count > limit else { return text }
        switch keep {
        case .head:
            return String(text.prefix(max(1, limit - 1))) + "…"
        case .tail:
            return "…" + String(text.suffix(max(1, limit - 1)))
        }
    }

    /// The user's home → `~`, in every spelling it reaches text in: as
    /// given, symlink-resolved, and under the `/System/Volumes/Data`
    /// firmlink (and `/private` for a home under `/var` or `/tmp`). Only at a
    /// path boundary: `/Users/alice2` is not `/Users/alice`. Then every
    /// other `Users/<name>` or `home/<name>` path component, whatever
    /// directories come before it, → `Users/<user>`.
    public static func redactingHomePaths(_ text: String, home: String = RealHomeDirectory.path) -> String {
        var out = text
        for variant in homeVariants(home) {
            guard let own = try? NSRegularExpression(
                pattern: "(?<![A-Za-z0-9._~-])" + NSRegularExpression.escapedPattern(for: variant) + "(?=/|$|[^A-Za-z0-9._@+-])"
            ) else { continue }
            out = own.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "~")
        }
        out = otherHomes.stringByReplacingMatches(
            in: out, range: NSRange(out.startIndex..., in: out),
            withTemplate: "/$1/" + NSRegularExpression.escapedTemplate(for: otherUserPlaceholder)
        )
        return out
    }

    /// `/Users/<name>` or `/home/<name>` as path components, anywhere in a
    /// path (`/System/Volumes/Data/Users/<name>` included). `Shared` is not
    /// a person.
    private static let otherHomes = try! NSRegularExpression(
        pattern: "/(Users|home)/(?!Shared(?:/|$|[^A-Za-z0-9._@+-]))[^/\\s\"'`:;,)\\]}<>]+"
    )

    private static let variantLock = NSLock()
    private nonisolated(unsafe) static var variantCache: [String: [String]] = [:]

    /// Every spelling of `home`, longest first, so a prefixed form is
    /// replaced whole before its shorter suffix could match inside it.
    static func homeVariants(_ home: String) -> [String] {
        variantLock.lock()
        defer { variantLock.unlock() }
        if let cached = variantCache[home] { return cached }
        let trimmed = home.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return [] }
        let clean = "/" + trimmed
        let resolved = URL(fileURLWithPath: clean).resolvingSymlinksInPath().path
        var forms = [clean, resolved]
        for form in [clean, resolved] {
            let base = form.hasPrefix("/System/Volumes/Data/") ? String(form.dropFirst("/System/Volumes/Data".count)) : form
            forms.append(base)
            forms.append("/System/Volumes/Data" + base)
            if base.hasPrefix("/var/") || base.hasPrefix("/tmp/") { forms.append("/private" + base) }
            if base.hasPrefix("/private/") { forms.append(String(base.dropFirst("/private".count))) }
        }
        var seen = Set<String>()
        let variants = forms.filter { $0.count > 1 && seen.insert($0).inserted }.sorted { $0.count > $1.count }
        variantCache[home] = variants
        return variants
    }

    /// A last pass over a whole request, at the one place every application
    /// sends through (`InsightModelClient`): every string of the state, the
    /// instructions and option descriptions get `redactingHomePaths`.
    /// Option ids are left alone — answers come back under them.
    public static func redactingHomePaths(_ request: DecisionRequest, home: String) -> DecisionRequest {
        var copy = request
        copy.state = redactingHomePaths(request.state, home: home)
        copy.questions = request.questions.map { question in
            var question = question
            question.instructions = redactingHomePaths(question.instructions, home: home)
            if case let .choice(options) = question.kind {
                question.kind = .choice(options: options.map { option in
                    var option = option
                    option.description = option.description.map { redactingHomePaths($0, home: home) }
                    return option
                })
            }
            return question
        }
        return copy
    }

    static func redactingHomePaths(_ value: JSONValue, home: String) -> JSONValue {
        switch value {
        case let .string(text): .string(redactingHomePaths(text, home: home))
        case let .array(items): .array(items.map { redactingHomePaths($0, home: home) })
        case let .object(fields): .object(fields.mapValues { redactingHomePaths($0, home: home) })
        default: value
        }
    }

    static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Lowercased words of at least `minimumLength` letters or digits —
    /// what the rules match keywords and project names against.
    public static func words(_ text: String?, minimumLength: Int = 2) -> [String] {
        guard let text else { return [] }
        return text.lowercased()
            .split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "-_.")) }
            .filter { $0.count >= minimumLength }
    }
}
