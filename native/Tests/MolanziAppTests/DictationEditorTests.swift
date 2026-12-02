import MolanziCore
import XCTest
@testable import MolanziApp
@testable import MolanziVoice

@MainActor
final class DictationEditorTests: XCTestCase {
    func testMaskNeverBecomesPartOfAKey() {
        XCTAssertEqual(KeyMask.typed(KeyMask.text), "")
        XCTAssertEqual(KeyMask.typed(KeyMask.text + "sk-new"), "sk-new")
        XCTAssertEqual(KeyMask.typed(String(KeyMask.text.dropLast())), "")
        XCTAssertEqual(KeyMask.typed("sk-new"), "sk-new")
    }

    func testDemoKeepsKeysAndHistoryInMemory() async throws {
        let model = AppModel(demo: true)
        XCTAssertFalse(model.voice.hasKey(.google, ""))
        XCTAssertTrue(model.voice.saveKey("k", .google, ""))
        XCTAssertTrue(model.voice.hasKey(.google, ""))
        let models = try await model.voice.models(.google, .speech, "")
        XCTAssertFalse(models.isEmpty)
        XCTAssertTrue(model.voice.saveKey("", .google, ""))
        XCTAssertFalse(model.voice.hasKey(.google, ""))
        XCTAssertEqual(model.history.records, [])
    }

    func testSavingALongInstructionIsNamedNotIncomplete() {
        let model = AppModel(demo: true)
        var snapshot = DeviceSnapshot()
        snapshot.demo = true
        snapshot.hostKeymap = .defaultKeymap
        model.receive(snapshot)
        let long = DictationPreset(textProvider: .openAI, textModel: "m", instructions: String(repeating: "a", count: 32_001))
        XCTAssertNil(model.saveLibraryAction(id: nil, name: "x", action: .dictation(long)))
        XCTAssertEqual(model.notice.map(model.displayError), "Cleanup instructions are too long: 32001 of 32000 characters.")
        let fits = DictationPreset(textProvider: .openAI, textModel: "m", instructions: String(repeating: "a", count: 20_000))
        XCTAssertNotNil(model.saveLibraryAction(id: nil, name: "x", action: .dictation(fits)))
    }
}
