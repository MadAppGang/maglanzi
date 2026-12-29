import CoreGraphics
import XCTest
@testable import MolanziCore

final class KeyboardIdentitySpecTests: XCTestCase {
    // REQ-1
    func testOnlyPhysicalKeysAndKeyboardTriggersHaveReleaseGestures() {
        for i in -2...133 {
            let device = (0...5).contains(i), turn = (4...5).contains(i), trigger = (100...131).contains(i)
            XCTAssertEqual(ControlSlot.isDevice(i), device, "index \(i)")
            XCTAssertEqual(ControlSlot.isKnobTurn(i), turn, "index \(i)")
            XCTAssertEqual(ControlSlot.isKeyboardTrigger(i), trigger, "index \(i)")
            XCTAssertEqual(ControlSlot.isRoutable(i), device || trigger, "index \(i)")
            XCTAssertEqual(ControlSlot.isPressable(i), (device && !turn) || trigger, "index \(i)")
        }
    }

    // REQ-2
    func testModifierIdentitiesSurviveHIDAndVirtualKeyConversion() {
        let pairs: [(ModifierKey, ModifierKey, UInt8, CGEventFlags)] = [
            (.leftControl, .rightControl, 0xE0, .maskControl), (.leftShift, .rightShift, 0xE1, .maskShift),
            (.leftOption, .rightOption, 0xE2, .maskAlternate), (.leftCommand, .rightCommand, 0xE3, .maskCommand)
        ]
        for (left, right, code, family) in pairs {
            XCTAssertNotEqual(left.sideFlag, right.sideFlag)
            XCTAssertNotEqual(left.virtualKey, right.virtualKey)
            for (key, hid) in [(left, code), (right, code + 4)] {
                XCTAssertEqual(key.hidCode, hid)
                XCTAssertEqual(ModifierKey(hidCode: hid), key)
                XCTAssertEqual(ModifierKey(virtualKey: key.virtualKey), key)
                XCTAssertEqual(key.familyFlag, family)
                XCTAssertEqual(key.isRight, key == right)
            }
        }
    }

    // REQ-2
    func testChordValidityCollisionAndTriggerTitles() throws {
        let chord = KeyChord.combination(modifiers: [.rightOption], keyCode: 0x29)
        XCTAssertTrue(chord.isValid)
        XCTAssertFalse(chord.collides(with: .combination(modifiers: [.leftOption], keyCode: 0x29)))
        XCTAssertTrue(chord.collides(with: chord))
        for key: UInt8 in [0x29, 1, 0x39, 0xE3, 0xFF] {
            XCTAssertFalse(KeyChord.combination(modifiers: [], keyCode: key).isValid)
        }
        let trigger = KeyboardTrigger(index: 101, chord: chord)
        XCTAssertEqual(trigger.id, 101)
        XCTAssertEqual(trigger.title, chord.label)
        var named = trigger
        named.name = "Cancel selection"
        XCTAssertEqual(named.title, "Cancel selection")
        XCTAssertEqual(try JSONDecoder().decode(KeyboardTrigger.self, from: JSONEncoder().encode(named)), named)
    }

    // REQ-2
    func testRecorderCompletesACombinationOnKeyDownWithoutLosingSides() throws {
        var session = TriggerRecordingSession()
        let flags = ModifierKey.flags(for: [.leftShift, .rightCommand]).rawValue
        try session.receiveFlagsChanged(keyCode: ModifierKey.rightCommand.virtualKey, flags: ModifierKey.rightCommand.flags.rawValue)
        try session.receiveFlagsChanged(keyCode: ModifierKey.leftShift.virtualKey, flags: flags)
        XCTAssertFalse(session.isComplete)
        XCTAssertEqual(session.heldModifiers, [.leftShift, .rightCommand])
        XCTAssertFalse(session.preview.isEmpty)
        try session.receiveKeyDown(keyCode: 49, flags: flags)
        XCTAssertEqual(session.chord, .combination(modifiers: [.leftShift, .rightCommand], keyCode: 0x2C))
        XCTAssertTrue(session.isComplete)
    }

    // REQ-2
    func testRecorderDistinguishesCleanModifierReleaseFromTwoModifiers() throws {
        let right = ModifierKey.rightOption, left = ModifierKey.leftOption
        var solo = TriggerRecordingSession(), combined = TriggerRecordingSession()
        try solo.receiveFlagsChanged(keyCode: right.virtualKey, flags: right.flags.rawValue)
        XCTAssertNil(solo.chord)
        try solo.receiveFlagsChanged(keyCode: right.virtualKey, flags: 0)
        XCTAssertEqual(solo.chord, .modifier(right))
        for (key, flags) in [(right, right.flags), (left, right.flags.union(left.flags)), (left, right.flags), (right, CGEventFlags())] {
            try combined.receiveFlagsChanged(keyCode: key.virtualKey, flags: flags.rawValue)
        }
        XCTAssertNil(combined.chord)
    }

    // REQ-2
    func testRecorderRejectsBareEscapeCapsLockAndUnknownKey() {
        for (key, error): (UInt16, TriggerRecordingError) in [(53, .escapeAlone), (65535, .unsupportedKey(65535))] {
            var session = TriggerRecordingSession()
            XCTAssertThrowsError(try session.receiveKeyDown(keyCode: key, flags: 0)) { XCTAssertEqual($0 as? TriggerRecordingError, error) }
            XCTAssertNil(session.chord)
        }
        var session = TriggerRecordingSession()
        XCTAssertThrowsError(try session.receiveFlagsChanged(keyCode: 57, flags: CGEventFlags.maskAlphaShift.rawValue)) { XCTAssertEqual($0 as? TriggerRecordingError, .capsLock) }
        XCTAssertNil(session.chord)
    }
}
