import Foundation
import MolanziCore
import XCTest
@testable import MolanziVoice

/// Provider keys for tests that call real services, read from the file `tools/test-keys.py` writes.
/// The Keychain is never read here, and a missing file or key skips the test.
enum TestKeys {
    static var file: URL {
        let path = ProcessInfo.processInfo.environment["MOLANZI_TEST_KEYS"] ?? "~/.config/olanzi/test-keys.env"
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    static func load() -> [String: String] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [:] }
        var keys: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let line = line.trimmingCharacters(in: .whitespaces)
            guard !line.hasPrefix("#"), let equals = line.firstIndex(of: "=") else { continue }
            keys[line[..<equals].trimmingCharacters(in: .whitespaces)] = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
        }
        return keys.filter { !$0.value.isEmpty }
    }

    /// A backend that takes its keys from the file.
    static func backend() -> UnifiedVoiceBackend {
        let keys = load()
        return UnifiedVoiceBackend(key: { provider, _ in keys[provider.rawValue] })
    }

    static func require(_ provider: VoiceProvider) throws {
        guard load()[provider.rawValue] != nil else { throw XCTSkip("no \(provider.rawValue) key in \(file.path)") }
    }
}

final class TestKeysTests: XCTestCase {
    func testFileFormat() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try "# note\nanthropic = a-1\ngoogle=\nopenAI=b=2\n".write(to: file, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: file) }
        setenv("MOLANZI_TEST_KEYS", file.path, 1)
        defer { unsetenv("MOLANZI_TEST_KEYS") }
        XCTAssertEqual(TestKeys.load(), ["anthropic": "a-1", "openAI": "b=2"])
        let backend = TestKeys.backend()
        XCTAssertEqual(try backend.requireKey(.anthropic, DictationPreset()), "a-1")
        XCTAssertThrowsError(try backend.requireKey(.google, DictationPreset()))
    }

    /// Set MOLANZI_LIVE_KEYS to list the models each provider with a key offers.
    func testRealProviders() async throws {
        guard ProcessInfo.processInfo.environment["MOLANZI_LIVE_KEYS"] != nil else { throw XCTSkip("set MOLANZI_LIVE_KEYS") }
        let keys = TestKeys.load()
        guard !keys.isEmpty else { throw XCTSkip("no keys in \(TestKeys.file.path)") }
        for provider in VoiceProvider.allCases where keys[provider.rawValue] != nil {
            for purpose in [VoiceModelCatalog.Purpose.speech, .text] where purpose == .speech ? provider.supportsSpeech : provider.supportsText {
                do {
                    let models = try await VoiceModelCatalog.models(for: provider, purpose: purpose, key: keys[provider.rawValue]!)
                    print("KEYS", provider.rawValue, purpose, models.count, models.joined(separator: " "))
                } catch { print("KEYS", provider.rawValue, purpose, "failed:", ProviderMessage.describe(error)) }
            }
        }
    }
}
