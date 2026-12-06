import AppKit
import AuthenticationServices
import MolanziVoice

/// Google's sign-in page in a system browser sheet, which hands the redirect back to Molanzi.
@MainActor
enum GoogleSignIn {
    /// Molanzi's Google Cloud client for Apple apps. A native client has no secret, so the ID may ship in the app.
    static let clientID = "362923044581-o1fmua36hu20ckjq9njr9q885dtvorin.apps.googleusercontent.com"

    static func calendarSource(defaults: UserDefaults = .standard) -> GoogleCalendarSource {
        GoogleCalendarSource(clientID: clientID, authorize: { url, scheme in try await open(url, scheme: scheme) }, defaults: defaults)
    }

    private static var current: (session: ASWebAuthenticationSession, anchor: Anchor)?

    static func open(_ url: URL, scheme: String) async throws -> URL {
        current?.session.cancel()
        return try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: url, callbackURLScheme: scheme) { callback, error in
                Task { @MainActor in current = nil }
                if let callback { continuation.resume(returning: callback) } else {
                    continuation.resume(throwing: error ?? GoogleCalendarError.signIn("Google sign-in ended without an answer."))
                }
            }
            let anchor = Anchor()
            session.presentationContextProvider = anchor
            session.prefersEphemeralWebBrowserSession = false
            current = (session, anchor)
            if !session.start() {
                current = nil
                continuation.resume(throwing: GoogleCalendarError.signIn("macOS could not open Google's sign-in page."))
            }
        }
    }

    private final class Anchor: NSObject, ASWebAuthenticationPresentationContextProviding {
        func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
            MainActor.assumeIsolated { NSApp.keyWindow ?? NSApp.windows.first { $0.isVisible } ?? NSWindow() }
        }
    }
}
