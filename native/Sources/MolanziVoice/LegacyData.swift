import Foundation
import Security

/// Brings over what the app saved under its earlier name, Olanzi: the data folder, the preferences and the API keys.
/// It runs once, before anything reads or writes the new locations, and never deletes the old preferences or keys.
public enum LegacyData {
    public static let oldBundleIdentifier = "com.mrcroxx.olanzi"
    static let doneKey = "migratedFromOlanzi"

    public static func migrate(defaults: UserDefaults = .standard,
                               support: URL = FileManager.default.homeDirectoryForCurrentUser
                                   .appendingPathComponent("Library/Application Support")) {
        guard !defaults.bool(forKey: doneKey) else { return }
        moveFolder(from: support.appendingPathComponent("Olanzi"), to: support.appendingPathComponent("Molanzi"))
        copyPreferences(from: defaults.persistentDomain(forName: oldBundleIdentifier) ?? [:], into: defaults)
        copyKeys(from: oldBundleIdentifier + ".voice", to: VoiceKeychain.service)
        defaults.set(true, forKey: doneKey)
    }

    /// The folder holds downloaded models of several gigabytes, so it moves rather than copies.
    static func moveFolder(from old: URL, to new: URL) {
        let files = FileManager.default
        guard files.fileExists(atPath: old.path) else { return }
        if !files.fileExists(atPath: new.path) {
            try? files.moveItem(at: old, to: new)
            return
        }
        // Something already created the new folder: bring over each item it does not have yet.
        let items = (try? files.contentsOfDirectory(at: old, includingPropertiesForKeys: nil)) ?? []
        for item in items where !files.fileExists(atPath: new.appendingPathComponent(item.lastPathComponent).path) {
            try? files.moveItem(at: item, to: new.appendingPathComponent(item.lastPathComponent))
        }
    }

    /// Settings already made under the new name win.
    static func copyPreferences(from old: [String: Any], into defaults: UserDefaults) {
        for (key, value) in old where defaults.object(forKey: key) == nil {
            defaults.set(value, forKey: key)
        }
    }

    /// macOS may ask once per key, because the keys belong to the app's earlier identity.
    static func copyKeys(from oldService: String, to newService: String) {
        let list: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: oldService,
                                   kSecMatchLimit as String: kSecMatchLimitAll, kSecReturnAttributes as String: true]
        var found: CFTypeRef?
        guard SecItemCopyMatching(list as CFDictionary, &found) == errSecSuccess,
              let items = found as? [[String: Any]] else { return }
        for account in items.compactMap({ $0[kSecAttrAccount as String] as? String }) {
            let target: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: newService,
                                         kSecAttrAccount as String: account]
            guard SecItemCopyMatching(target as CFDictionary, nil) == errSecItemNotFound else { continue }
            var request: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: oldService,
                                          kSecAttrAccount as String: account, kSecReturnData as String: true]
            var data: CFTypeRef?
            guard SecItemCopyMatching(request as CFDictionary, &data) == errSecSuccess, let value = data as? Data else { continue }
            request = target
            request[kSecValueData as String] = value
            SecItemAdd(request as CFDictionary, nil)
        }
    }
}
