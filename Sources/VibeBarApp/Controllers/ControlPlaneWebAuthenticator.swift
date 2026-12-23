import AppKit
import AuthenticationServices
import VibeBarCore

/// The hosted relay's GitHub sign-in in a system web sheet.
///
/// `prefersEphemeralWebBrowserSession` is on. Signing in happens once per
/// group, when its first Mac is set up, so typing the GitHub password again
/// costs little; in exchange the sheet never silently reuses whichever
/// GitHub account the default browser happens to be signed in to, leaves no
/// control-plane cookie behind in that browser, and needs no "wants to use
/// … to sign in" prompt. The control plane's one-time nonce cookie lives
/// for the sheet's own session, which is all the start-to-callback round
/// trip needs. The callback scheme is intercepted by the session itself, so
/// `vibebar://` is not registered with Launch Services.
struct ControlPlaneWebAuthenticator: ControlPlaneWebAuthenticating {
    func authenticate(_ url: URL, callbackScheme: String) async throws -> URL {
        let box = await SessionBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                Task { @MainActor in
                    box.start(url: url, scheme: callbackScheme, continuation: continuation)
                }
            }
        } onCancel: {
            Task { @MainActor in box.cancel() }
        }
    }
}

/// Resumes its continuation exactly once: from the session's completion
/// handler, from a failed start, or from `cancel()` itself — which does not
/// count on the session calling its handler after `cancel()`.
@MainActor
private final class SessionBox: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<URL, Error>?
    private var cancelled = false

    func start(url: URL, scheme: String, continuation: CheckedContinuation<URL, Error>) {
        guard !cancelled else {
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        let session = ASWebAuthenticationSession(url: url, callback: .customScheme(scheme)) { [weak self] returned, error in
            let result: Result<URL, Error>
            if let returned {
                result = .success(returned)
            } else if let error = error as? ASWebAuthenticationSessionError, error.code == .canceledLogin {
                result = .failure(ControlPlaneError.signInCancelled)
            } else {
                result = .failure(ControlPlaneError.signInFailed(.unknown))
            }
            Task { @MainActor in self?.finish(result) }
        }
        session.prefersEphemeralWebBrowserSession = true
        session.presentationContextProvider = self
        self.session = session
        if !session.start() {
            finish(.failure(ControlPlaneError.signInFailed(.unknown)))
        }
    }

    func cancel() {
        cancelled = true
        let session = self.session
        finish(.failure(CancellationError()))
        session?.cancel()
    }

    private func finish(_ result: Result<URL, Error>) {
        session = nil
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume(with: result)
    }

    nonisolated func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        MainActor.assumeIsolated {
            NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible } ?? NSWindow()
        }
    }
}
