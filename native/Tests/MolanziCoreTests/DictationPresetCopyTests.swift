import XCTest
@testable import MolanziCore

final class DictationPresetCopyTests: XCTestCase {
    private let microphone = SavedMicrophone(uid: "AppleUSBAudioEngine:Desk:1", name: "Desk Mic")

    func testPresetWithoutMicrophoneEncodesNoMicrophoneKey() throws {
        let data = try JSONEncoder().encode(DictationPreset())
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["microphone"])
        XCTAssertNil(try JSONDecoder().decode(DictationPreset.self, from: data).microphone)
    }

    func testPresetWithMicrophoneRoundTrips() throws {
        let preset = DictationPreset(translateTo: "de", microphone: microphone)
        let data = try JSONEncoder().encode(preset)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(object["microphone"] as? [String: String], ["uid": microphone.uid, "name": microphone.name])
        XCTAssertEqual(try JSONDecoder().decode(DictationPreset.self, from: data), preset)
    }

    func testPresetSavedBeforeMicrophonesDecodesUnchanged() throws {
        let old = #"{"speechProvider":"openAI","speechModel":"gpt-transcribe","textModel":"","instructions":"","baseURL":"","pastes":true,"copies":false}"#
        let preset = try JSONDecoder().decode(DictationPreset.self, from: Data(old.utf8))
        XCTAssertNil(preset.microphone)
        XCTAssertFalse(preset.copies)
        XCTAssertEqual(preset, DictationPreset(copies: false))
    }

    func testMicrophoneWithNulIsRejected() {
        let preset = DictationPreset(microphone: SavedMicrophone(uid: "a\0b", name: "Mic"))
        XCTAssertEqual(preset.problems, [.unsupportedCharacter])
    }

    private func library() -> [NamedHostAction] {
        [NamedHostAction(name: "Plain", slot: 0, action: .dictation(DictationPreset())),
         NamedHostAction(name: "German", slot: 1, action: .dictation(DictationPreset(textProvider: .openAI, textModel: "m",
                                                                                     translateTo: "de", microphone: microphone))),
         NamedHostAction(name: "Notes", slot: 2, action: .dictation(DictationPreset(pastes: false))),
         NamedHostAction(name: "Script", slot: 0, action: .script(ScriptAction(source: "echo hi")))]
    }

    func testDuplicateFollowsOriginalWithFreshIDAndEverySetting() throws {
        let library = library()
        let newID = UUID()
        let result = try XCTUnwrap(library.duplicating(library[1].id, as: newID))
        XCTAssertEqual(result.copy.id, newID)
        XCTAssertNotEqual(result.copy.id, library[1].id)
        XCTAssertEqual(result.copy.name, "German copy")
        XCTAssertEqual(result.copy.action, library[1].action)
        XCTAssertEqual(result.library.map(\.name), ["Plain", "German", "German copy", "Notes", "Script"])
        // Slot 2 is taken, so the copy gets the next free dictation slot; the script's slot does not count.
        XCTAssertEqual(result.copy.slot, 3)
        XCTAssertEqual(Array(result.library[0...1]) + Array(result.library[3...]), library)
    }

    func testDuplicateTakesTheSlotRightAfterWhenFree() throws {
        let library = library().filter { $0.name != "Notes" }
        XCTAssertEqual(try XCTUnwrap(library.duplicating(library[1].id)).copy.slot, 2)
    }

    func testDuplicateOfLastSlotWrapsToFirstFreeSlot() throws {
        let library = [NamedHostAction(name: "Last", slot: 15, action: .dictation(DictationPreset())),
                       NamedHostAction(name: "First", slot: 0, action: .dictation(DictationPreset()))]
        XCTAssertEqual(try XCTUnwrap(library.duplicating(library[0].id)).copy.slot, 1)
    }

    func testDuplicateNeedsAFreeSlotAndAnExistingEntry() {
        let full = (0..<NamedHostAction.slotCount).map { NamedHostAction(name: "V\($0)", slot: $0, action: .dictation(DictationPreset())) }
        XCTAssertNil(full.duplicating(full[3].id))
        XCTAssertNil(library().duplicating(UUID()))
    }

    func testCopyNameFitsTheNameLimit() throws {
        let long = String(repeating: "a", count: NamedHostAction.maximumNameLength)
        let name = NamedHostAction.copyName(long)
        XCTAssertEqual(name.count, NamedHostAction.maximumNameLength)
        XCTAssertTrue(name.hasSuffix(" copy"))
        XCTAssertNoThrow(try NamedHostAction(name: name, slot: 0, action: .dictation(DictationPreset())).validate())
    }
}
