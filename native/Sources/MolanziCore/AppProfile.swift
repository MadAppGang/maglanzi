import Foundation

/// An app that switches to a profile when it comes to the front.
public struct ProfileApp: Codable, Equatable, Hashable, Sendable {
    public var bundleIdentifier: String
    public var name: String

    public init(bundleIdentifier: String, name: String) {
        self.bundleIdentifier = bundleIdentifier
        self.name = name
    }
}

/// A complete set of control actions used while one of its apps is in front.
public struct AppProfile: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var apps: [ProfileApp]
    public var keymap: HostKeymap

    public init(id: UUID = UUID(), name: String, apps: [ProfileApp] = [], keymap: HostKeymap) {
        self.id = id
        self.name = name
        self.apps = apps
        self.keymap = keymap
    }

    public func validate() throws {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, name.count <= 80 else { throw HostKeymapError.invalidName }
        try keymap.validate()
    }
}

public enum AppProfiles {
    public static let maximumCount = 30

    /// The profile for the app in front; nil means the default actions.
    public static func profile(for bundleIdentifier: String?, in profiles: [AppProfile]) -> AppProfile? {
        guard let bundleIdentifier else { return nil }
        return profiles.first { $0.apps.contains { $0.bundleIdentifier == bundleIdentifier } }
    }

    /// Every profile is valid and an app belongs to at most one profile.
    public static func validate(_ profiles: [AppProfile]) throws {
        guard profiles.count <= maximumCount, Set(profiles.map(\.id)).count == profiles.count else { throw AppProfileError.invalidList }
        var seen = Set<String>()
        for profile in profiles {
            try profile.validate()
            for app in profile.apps where !seen.insert(app.bundleIdentifier).inserted { throw AppProfileError.appInTwoProfiles(app.name) }
        }
    }
}

public enum AppProfileError: LocalizedError, Equatable {
    case invalidList, appInTwoProfiles(String)
    public var errorDescription: String? {
        switch self {
        case .invalidList: return "The app profiles could not be saved."
        case .appInTwoProfiles(let name): return name + " belongs to two profiles. An app can switch to only one profile."
        }
    }
}

/// App profiles on this Mac, readable by this user only. A file that cannot be read is kept, never overwritten.
public final class AppProfileStore: @unchecked Sendable {
    public let url: URL
    private let lock = NSLock()

    public init(url: URL? = nil) {
        self.url = url ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Molanzi/app-profiles.json")
    }

    public func load() throws -> [AppProfile] {
        lock.lock(); defer { lock.unlock() }
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let data = try Data(contentsOf: url)
        guard data.count <= HostKeymap.maximumJSONBytes * AppProfiles.maximumCount else { throw HostKeymapError.tooLarge }
        let profiles = try JSONDecoder().decode([AppProfile].self, from: data)
        try AppProfiles.validate(profiles)
        return profiles
    }

    public func save(_ profiles: [AppProfile]) throws {
        try AppProfiles.validate(profiles)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(profiles)
        lock.lock(); defer { lock.unlock() }
        let folder = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
