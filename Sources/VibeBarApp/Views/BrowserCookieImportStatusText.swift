import SwiftUI
import VibeBarCore

/// What the last browser import did, drawn under its Import button.
struct BrowserCookieImportStatusText: View {
    let status: BrowserCookieImportStatus
    /// The inputs are data and do not move with the language; this does, so
    /// SwiftUI redraws the line when it changes.
    private let language = LanguageStamp.current

    var body: some View {
        Text(status.message)
            .font(.caption2)
            .foregroundStyle(tint)
            .fixedSize(horizontal: false, vertical: true)
            .help(status.help)
    }

    private var tint: Color {
        switch status.tone {
        case .progress: .secondary
        case .success: .green
        case .attention: .orange
        }
    }
}
