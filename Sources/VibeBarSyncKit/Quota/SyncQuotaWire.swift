import Foundation

/// Field rules the `quota` and `quota-forecast` collections share. Core's
/// `SyncQuota` forwards to these, so a viewer and the Mac accept exactly the
/// same labels and instants.
package enum SyncQuotaWire {
    /// Whole seconds since 1970 for an instant the wire can carry, or nil.
    package static func seconds(_ date: Date) -> Int64? {
        let seconds = date.timeIntervalSince1970
        guard (1...32_503_680_000).contains(seconds) else { return nil }
        return Int64(seconds)
    }

    private static let uuid = try! NSRegularExpression(pattern: #"(?i)[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}"#)

    /// A label safe to publish: bounded, no control or format characters, no
    /// `@`, no UUID and nothing credential-shaped.
    package static func safeLabel(_ raw: String?, limit: Int) -> String? {
        guard let raw, raw.utf8.count <= limit, !raw.contains("@"),
              !raw.unicodeScalars.contains(where: {
                  CharacterSet.controlCharacters.contains($0) || $0.properties.generalCategory == .format
              }),
              uuid.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) == nil else { return nil }
        return VisibleSecretRedactor.dropIfSensitive(raw)
    }

    /// A plan badge safe to publish: `safeLabel`, and nothing a custom
    /// badge could carry that is not a plan name — no path separator (`/`
    /// or `\`), no `~`-prefixed path, and a single line. A badge that fails
    /// is not published; the viewer formats the raw plan instead.
    package static func safePlanLabel(_ raw: String?, limit: Int) -> String? {
        guard let label = safeLabel(raw, limit: limit), !label.contains("/"), !label.contains("\\"),
              !label.trimmingCharacters(in: .whitespaces).hasPrefix("~"),
              !label.unicodeScalars.contains(where: {
                  CharacterSet.newlines.contains($0)
                      || [.lineSeparator, .paragraphSeparator].contains($0.properties.generalCategory)
              }) else { return nil }
        return label
    }
}
