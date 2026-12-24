import SwiftUI
import VibeBarCore

/// What the last browser import did, drawn under its Import button.
struct BrowserCookieImportStatusText: View {
    let status: BrowserCookieImportStatus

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
