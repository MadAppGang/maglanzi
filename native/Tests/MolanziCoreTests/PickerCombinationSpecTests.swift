import XCTest
@testable import MolanziCore

final class PickerCombinationSpecTests: XCTestCase {
    // REQ-14
    func testPickerListsAllKeySectionsButNoRecordingOrLibraryModes() {
        XCTAssertEqual(KeyCatalog.pickerSections, ["Common", "Navigation", "Modifiers", "Letters", "Numbers", "Symbols", "Function Keys", "Keypad"])
    }

    // REQ-14
    func testTogglingAcrossSectionsProducesCanonicalEntriesAndClearRestoresPlainKey() {
        let order: [UInt8] = [0xE0, 0xE4, 0xE2, 0xE6, 0xE1, 0xE5, 0xE3, 0xE7, 1]
        var selection = KeyCombination(modifiers: [0x06])
        XCTAssertTrue(selection.isEmpty)
        for code in order.reversed() { selection.toggle(code) }
        selection.toggle(0x06)
        XCTAssertEqual(selection.modifierEntries.map(\.code), order)
        for code: UInt8 in [0x06, 0x1E, 0x3A, 0x59] {
            XCTAssertEqual(selection.entries(completing: code).map(\.code), order + [code])
        }
        XCTAssertEqual(selection.entries(completing: 0xE4).map(\.code), order)
        selection.toggle(0xE3)
        XCTAssertFalse(selection.contains(0xE3))
        XCTAssertTrue(selection.contains(0xE7))
        selection.clear()
        XCTAssertEqual(selection.entries(completing: 0x06), [KeyEntry(code: 0x06)])
    }

    // REQ-14
    func testOnlyDistinctModifiersWithOneRegularKeySeedSelection() {
        func action(_ codes: [UInt8]) -> HostAction { .keyboard(codes.map { KeyEntry(code: $0) }) }
        let selection = KeyCombination(seeding: action([0xE2, 0xE7, 0x59]))
        XCTAssertEqual(selection.modifiers, [0xE2, 0xE7])
        XCTAssertEqual(HostAction.keyboard(selection.entries(completing: 0x59)), action([0xE2, 0xE7, 0x59]))
        for other: HostAction? in [nil, .momentaryLayer(1), action([0xE3]), action([0xE3, 4, 5]), action([0xE3, 0xE3, 4])] {
            XCTAssertTrue(KeyCombination(seeding: other).isEmpty)
        }
    }
}
