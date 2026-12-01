import Foundation
import OlanziCore
import Security

/// Keys live in the login Keychain. Custom keys are per host, so an imported address cannot get another server's key.
public enum VoiceKeychain {
    private static let service = "com.mrcroxx.olanzi.voice"

    static func account(for provider: VoiceProvider, baseURL: String) -> String? {
        guard provider == .custom else { return provider.rawValue }
        guard let url = URL(string: baseURL), let host = url.host, !host.isEmpty else { return nil }
        return "custom:\(url.scheme ?? "")://\(host):\(url.port ?? 0)"
    }

    private static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    public static func key(for provider: VoiceProvider, baseURL: String = "") -> String? {
        guard let account = account(for: provider, baseURL: baseURL) else { return nil }
        var request = query(account)
        request[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    public static func hasKey(for provider: VoiceProvider, baseURL: String = "") -> Bool {
        guard let account = account(for: provider, baseURL: baseURL) else { return false }
        return SecItemCopyMatching(query(account) as CFDictionary, nil) == errSecSuccess
    }

    /// An empty value deletes the key.
    @discardableResult
    public static func save(_ value: String, for provider: VoiceProvider, baseURL: String = "") -> Bool {
        guard let account = account(for: provider, baseURL: baseURL) else { return false }
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty {
            let status = SecItemDelete(query(account) as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let data = [kSecValueData as String: Data(value.utf8)] as CFDictionary
        let status = SecItemUpdate(query(account) as CFDictionary, data)
        guard status == errSecItemNotFound else { return status == errSecSuccess }
        var item = query(account)
        item[kSecValueData as String] = Data(value.utf8)
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
