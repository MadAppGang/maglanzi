import CoreGraphics
import XCTest
@testable import MolanziCore

final class KeyboardFilterSpecTests: XCTestCase {
    private let command = ModifierKey.rightCommand
    private let c: CGKeyCode = 8
    private func flags(_ key: ModifierKey, _ flags: CGEventFlags) -> KeyboardChordFilter.Input {
        .flagsChanged(keyCode: key.virtualKey, flags: flags)
    }
    private func check(_ filter: inout KeyboardChordFilter, _ event: KeyboardChordFilter.Input,
                       consume: Bool = false, signals: [KeyboardTriggerSignal] = [], file: StaticString = #filePath, line: UInt = #line) {
        let output = filter.handle(event)
        XCTAssertEqual(output.consume, consume, file: file, line: line)
        XCTAssertEqual(output.signals, signals, file: file, line: line)
    }
    private var combo: KeyboardTrigger { .init(index: 100, chord: .combination(modifiers: [command], keyCode: 6)) }
    private var solo: KeyboardTrigger { .init(index: 101, chord: .modifier(command)) }

    // REQ-3
    func testConsumedKeyOwnsItsRepeatAndReleaseEvenAfterModifierIsReleased() {
        var filter = KeyboardChordFilter(triggers: [combo])
        check(&filter, flags(command, command.flags.union([.maskSecondaryFn, .maskAlphaShift])))
        check(&filter, .keyDown(keyCode: c, autorepeat: false), consume: true, signals: [.press(100)])
        check(&filter, flags(command, []))
        check(&filter, .keyDown(keyCode: c, autorepeat: true), consume: true)
        check(&filter, .keyUp(keyCode: c), consume: true, signals: [.release(100)])
        check(&filter, .keyUp(keyCode: c))
        XCTAssertFalse(filter.isHolding)
    }

    // REQ-3
    func testNoModifiersWrongSideOrExtraModifierPassThrough() {
        for modifiers: [ModifierKey] in [[], [.leftCommand], [.rightCommand, .leftShift]] {
            var filter = KeyboardChordFilter(triggers: [combo]), held: CGEventFlags = []
            for key in modifiers { held.formUnion(key.flags); check(&filter, flags(key, held)) }
            check(&filter, .keyDown(keyCode: c, autorepeat: false))
            check(&filter, .keyUp(keyCode: c))
        }
    }

    // REQ-4
    func testLoneModifierAlwaysPassesThroughAndContaminationAbortsBeforeRelease() {
        for intrusion: KeyboardChordFilter.Input in [.pointer, .keyDown(keyCode: c, autorepeat: false), flags(.leftShift, command.flags.union(ModifierKey.leftShift.flags))] {
            var filter = KeyboardChordFilter(triggers: [solo])
            check(&filter, flags(command, command.flags), signals: [.press(101)])
            check(&filter, intrusion, signals: [.abort(101)])
            let remaining: CGEventFlags = { if case .flagsChanged = intrusion { return ModifierKey.leftShift.flags }; return [] }()
            check(&filter, flags(command, remaining), signals: [.release(101)])
            XCTAssertFalse(filter.isHolding)
        }
        var clean = KeyboardChordFilter(triggers: [solo])
        check(&clean, flags(command, command.flags), signals: [.press(101)])
        check(&clean, flags(command, []), signals: [.release(101)])
    }

    // REQ-4
    func testModifierDoesNotStartInMiddleOfAnUnmappedKeyHold() {
        var filter = KeyboardChordFilter(triggers: [solo])
        check(&filter, .keyDown(keyCode: c, autorepeat: false))
        check(&filter, flags(command, command.flags))
        check(&filter, .keyUp(keyCode: c))
        check(&filter, flags(command, []))
        check(&filter, flags(command, command.flags), signals: [.press(101)])
        check(&filter, flags(command, []), signals: [.release(101)])
    }

    // REQ-5
    func testResetAndReconfigurationBalanceHeldTriggerWithoutStealingStaleRelease() {
        for replace in [false, true] {
            var filter = KeyboardChordFilter(triggers: [combo])
            check(&filter, flags(command, command.flags))
            check(&filter, .keyDown(keyCode: c, autorepeat: false), consume: true, signals: [.press(100)])
            XCTAssertTrue(filter.isHolding)
            let releases = replace ? filter.update(triggers: [solo]) : filter.reset()
            XCTAssertEqual(releases, [.release(100)])
            XCTAssertFalse(filter.isHolding)
            check(&filter, .keyUp(keyCode: c))
            XCTAssertEqual(filter.reset(), [])
        }
    }
}
