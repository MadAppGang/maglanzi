import CoreGraphics
import XCTest
@testable import MolanziCore

final class KeyboardOutputSpecTests: XCTestCase {
    // REQ-11
    func testMappedCopyOmitsTriggerModifiersButKeepsIndependentShiftAndMarksEveryEvent() throws {
        let trigger = ModifierKey.flags(for: [.leftControl, .rightOption])
        let physical = trigger.union(ModifierKey.rightShift.flags)
        var events: [CGEvent] = []
        let emitter = MacKeyEmitter(hardwareFlags: { physical }, physicalModifiers: { physical }, post: { events.append($0) })
        let copy = [KeyEntry(code: 0xE3), KeyEntry(code: 6)]
        for down in [true, false] {
            try emitter.emit(entries: copy, pressed: down, suppressedPhysical: trigger)
        }
        XCTAssertEqual(events.map { $0.getIntegerValueField(.keyboardEventKeycode) }, [55, 8, 8, 55])
        XCTAssertEqual(MacKeyEmitter.ownEventMarker, 0x4D4C5A49)
        for event in events {
            XCTAssertEqual(event.getIntegerValueField(.eventSourceUserData), 0x4D4C5A49)
            XCTAssertTrue(event.flags.intersection(trigger).isEmpty)
            XCTAssertTrue(event.flags.contains(ModifierKey.rightShift.flags))
            if event.getIntegerValueField(.keyboardEventKeycode) == 8 { XCTAssertTrue(event.flags.contains(.maskCommand)) }
        }
    }

    // REQ-11
    func testSuppressingRightOptionLeavesPhysicalLeftOptionAndSyntheticCommandHeld() throws {
        let physical = ModifierKey.flags(for: [.leftOption, .rightOption])
        var events: [CGEvent] = []
        let emitter = MacKeyEmitter(hardwareFlags: { physical }, physicalModifiers: { physical }, post: { events.append($0) })
        for down in [true, false] {
            try emitter.emit(entries: [KeyEntry(code: 0x19)], pressed: down, heldModifiers: ModifierKey.leftCommand.flags, suppressedPhysical: ModifierKey.rightOption.flags)
        }
        XCTAssertEqual(events.count, 2)
        for event in events {
            XCTAssertTrue(event.flags.contains(ModifierKey.leftOption.flags))
            XCTAssertFalse(event.flags.contains(ModifierKey.rightOption.sideFlag))
            XCTAssertTrue(event.flags.contains(ModifierKey.leftCommand.flags))
        }
    }
}
