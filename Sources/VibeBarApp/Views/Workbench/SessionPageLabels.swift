import VibeBarCore

/// Picks the catalogue string for a session converter refusal. Every
/// string comes from `L10n`; this only chooses the key.
enum SessionPageLabels {
    static func convertError(_ error: SessionConversionError) -> String {
        switch error {
        case .unsupportedSource: L10n.Workbench.Sessions.Convert.Error.unsupportedSource
        case .sourceNotVerified: L10n.Workbench.Sessions.Convert.Error.sourceNotVerified
        case .sourceUnreadable: L10n.Workbench.Sessions.Transcript.readFailed
        case .noWorkingDirectory: L10n.Workbench.Sessions.Convert.Error.noWorkingDirectory
        case .workingDirectoryUnsupported: L10n.Workbench.Sessions.Convert.Error.workingDirectoryUnsupported
        case .nothingToConvert: L10n.Workbench.Sessions.Convert.Error.nothingToConvert
        case let .targetDirectoryMissing(folder): L10n.Workbench.Sessions.Convert.Error.targetDirectoryMissing(folder: folder)
        case .targetPathRejected: L10n.Workbench.Sessions.Convert.Error.targetPathRejected
        case .targetExists: L10n.Workbench.Sessions.Convert.Error.targetExists
        case let .writeFailed(reason): L10n.Workbench.Sessions.Convert.Error.writeFailed(reason: reason)
        case .verificationFailed: L10n.Workbench.Sessions.Convert.Error.verificationFailed
        }
    }
}

extension SessionConversionTarget {
    /// The harness the converter writes into, as it names itself; passed to
    /// the `workbench.sessions.convert.*` strings as `{harness}`.
    var harnessName: String {
        switch self {
        case .codex: "Codex"
        case .claudeCode: "Claude Code"
        }
    }
}
