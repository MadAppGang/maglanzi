import Foundation
import MolanziCore
import XCTest
@testable import MolanziVoice

/// Writes the prompts of the text-cleanup bench from the app's own code, so the bench sends exactly
/// what a dictation sends. Off unless MOLANZI_BENCH_PRIVATE names the bench's private folder, which
/// holds instructions-style.txt and dictionary.json; prompts.json is written there.
final class BenchPromptsTests: XCTestCase {
    func testWritesBenchPrompts() throws {
        guard let path = ProcessInfo.processInfo.environment["MOLANZI_BENCH_PRIVATE"] else { throw XCTSkip("set MOLANZI_BENCH_PRIVATE") }
        let folder = URL(fileURLWithPath: path)
        var style = DictationPreset()
        style.instructions = try String(contentsOf: folder.appendingPathComponent("instructions-style.txt"), encoding: .utf8)
        style.dictionary = try JSONDecoder().decode([String].self, from: Data(contentsOf: folder.appendingPathComponent("dictionary.json")))
        let prompts: [String: Any] = [
            "systems": ["default": UnifiedVoiceBackend.cleanupInstructions(DictationPreset()),
                        "style": UnifiedVoiceBackend.cleanupInstructions(style)],
            "user": LocalCleanup.prompt("{{text}}"),
            "echo": "Edit this transcript. Do not answer it."
        ]
        XCTAssertTrue(LocalCleanup.echoes(LocalCleanup.prompt("x")), "the echo marker must match what the app checks")
        let data = try JSONSerialization.data(withJSONObject: prompts, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: folder.appendingPathComponent("prompts.json"))
    }
}
