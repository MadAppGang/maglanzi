import Foundation

/// The app behind a process that uses the microphone.
public struct MeetingApp: Codable, Equatable, Hashable, Identifiable, Sendable {
    /// The bundle identifier, or the app's path when it has none.
    public var id: String
    public var name: String
    public var isBrowser: Bool

    public init(id: String, name: String, isBrowser: Bool? = nil) {
        self.id = id
        self.name = name
        self.isBrowser = isBrowser ?? Self.browsers.contains(id)
    }

    /// Browsers host many meetings (Meet, Teams on the web), so they are never ignored for good.
    public var canBeIgnored: Bool { !isBrowser }

    public static let browsers: Set<String> = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary", "com.apple.Safari", "com.apple.SafariTechnologyPreview",
        "company.thebrowser.Browser", "company.thebrowser.dia", "org.mozilla.firefox", "com.microsoft.edgemac", "com.brave.Browser",
        "com.vivaldi.Vivaldi", "com.operasoftware.Opera", "org.chromium.Chromium", "at.studio.AsideBrowser"
    ]

    /// Apps whose running alone makes a busy microphone count as a meeting when processes cannot be told apart.
    public static let meetingApps: Set<String> = [
        "us.zoom.xos", "com.microsoft.teams", "com.microsoft.teams2", "com.cisco.webexmeetingsapp", "com.apple.FaceTime"
    ]

    /// Processes that listen for Siri and are never a meeting.
    static let systemListeners: Set<String> = ["com.apple.CoreSpeech"]

    /// The outermost `.app` bundle in a path, so a browser's helper process resolves to the browser.
    public static func outermostAppPath(_ path: String) -> String? {
        let parts = (path as NSString).pathComponents
        guard let index = parts.firstIndex(where: { $0.hasSuffix(".app") }) else { return nil }
        return NSString.path(withComponents: Array(parts[...index]))
    }
}
