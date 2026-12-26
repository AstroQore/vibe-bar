import Foundation

/// § 9 step 1: text that looks like a credential is refused, and nothing of
/// it is stored. Builds on `VisibleSecretRedactor` (API keys, bearer
/// headers, JWTs, `password=`-style assignments) and adds the token shapes
/// agents most often paste: GitHub, GitLab, Slack, AWS, Google, Stripe,
/// Hugging Face, npm, SpaceXSI keys, PEM private keys and credentials in URLs.
///
/// The answer names the *kind* of match, never the matched text, so the
/// refusal itself cannot echo the secret back into a transcript.
public enum MemorySecretScanner {
    private static let patterns: [(name: String, regex: NSRegularExpression)] = [
        ("private key", #"-----BEGIN [A-Z ]*PRIVATE KEY-----"#),
        ("GitHub token", #"\b(?:ghp|gho|ghu|ghs|ghr)_[A-Za-z0-9]{30,}\b"#),
        ("GitHub token", #"\bgithub_pat_[A-Za-z0-9_]{40,}\b"#),
        ("GitLab token", #"\bglpat-[A-Za-z0-9_-]{20,}\b"#),
        ("Slack token", #"\bxox[abposr]-[A-Za-z0-9-]{10,}\b"#),
        ("AWS access key", #"\b(?:AKIA|ASIA)[0-9A-Z]{16}\b"#),
        ("Google API key", #"\bAIza[0-9A-Za-z_-]{35}\b"#),
        ("Stripe key", #"\b(?:sk|rk|pk)_(?:live|test)_[A-Za-z0-9]{16,}\b"#),
        ("Hugging Face token", #"\bhf_[A-Za-z0-9]{30,}\b"#),
        ("npm token", #"\bnpm_[A-Za-z0-9]{30,}\b"#),
        ("SpaceXSI key", #"\bxai-[A-Za-z0-9]{30,}\b"#),
        ("credentials in a URL", #"\b[a-z][a-z0-9+.-]*://[^\s/:@]+:[^\s/@]+@"#),
        ("session cookie", #"(?i)\b(?:sessionKey|__Secure-[A-Za-z0-9-]+|session_id|sid)=[A-Za-z0-9%._-]{16,}"#)
    ].compactMap { entry in
        (try? NSRegularExpression(pattern: entry.1)).map { (entry.0, $0) }
    }

    /// The first kind of credential found in any of `texts`, or `nil`.
    public static func finding(in texts: [String]) -> String? {
        for text in texts where !text.isEmpty {
            let range = NSRange(text.startIndex..., in: text)
            for pattern in patterns where pattern.regex.firstMatch(in: text, range: range) != nil {
                return pattern.name
            }
            if VisibleSecretRedactor.looksSensitive(text) {
                return "API key, token or password"
            }
        }
        return nil
    }
}
