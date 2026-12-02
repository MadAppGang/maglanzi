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

@MainActor
final class DictationDuplicateTests: XCTestCase {
    func testDuplicateKeepsAssignmentsOnTheOriginal() throws {
        let model = AppModel(demo: true)
        var snapshot = DeviceSnapshot()
        snapshot.demo = true
        snapshot.hostKeymap = .defaultKeymap
        model.receive(snapshot)
        let preset = DictationPreset(translateTo: "uk", microphone: SavedMicrophone(uid: "u", name: "Mic"))
        let first = try XCTUnwrap(model.saveLibraryAction(id: nil, name: "Voice", action: .dictation(preset)))
        let second = try XCTUnwrap(model.saveLibraryAction(id: nil, name: "Other", action: .dictation(DictationPreset())))
        XCTAssertTrue(model.assignLibraryAction(first))
        let copy = try XCTUnwrap(model.duplicateLibraryAction(first))
        XCTAssertNotEqual(copy, first)
        let items = model.libraryItems.filter { $0.kind == "dictation" }
        XCTAssertEqual(items.map(\.name), ["Voice", "Other", "Voice copy"])
        XCTAssertEqual(items.map(\.slot), [0, 1, 2])
        XCTAssertEqual(items.last?.action, .dictation(preset))
        XCTAssertEqual(model.usageCount(first), 1)
        XCTAssertEqual(model.usageCount(copy), 0)
        XCTAssertEqual(model.libraryItems.first { $0.id == second }?.slot, 1)
    }

    func testDuplicateStopsAtTheSlotLimit() throws {
        let model = AppModel(demo: true)
        var snapshot = DeviceSnapshot()
        snapshot.demo = true
        snapshot.hostKeymap = .defaultKeymap
        model.receive(snapshot)
        let ids = try (0..<NamedHostAction.slotCount).map { try XCTUnwrap(model.saveLibraryAction(id: nil, name: "V\($0)", action: .dictation(DictationPreset()))) }
        XCTAssertNil(model.duplicateLibraryAction(ids[0]))
        XCTAssertEqual(model.notice.map(model.displayError), "Each action type supports 16 slots (0–15).")
    }
}
