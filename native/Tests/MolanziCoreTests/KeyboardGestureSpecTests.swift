import XCTest
@testable import MolanziCore

final class KeyboardGestureSpecTests: XCTestCase {
    private let single = [KeyEntry(code: 4)], double = [KeyEntry(code: 5)], long = [KeyEntry(code: 6)]
    private func router(_ chord: KeyChord = .modifier(.rightCommand), double: Bool = false, long: Bool = false) -> GestureRouter {
        var map = HostKeymap.defaultKeymap
        map.setControl(.init(index: 0, press: self.double), layer: 0)
        map.addKeyboardTrigger(.init(index: 100, chord: chord), control: .init(index: 100, press: single, doublePress: double ? self.double : nil, longPress: long ? self.long : nil))
        var router = GestureRouter()
        _ = router.configure(map)
        return router
    }
    private func event(_ pressed: Bool, _ i: Int = 100) -> VendorKeyEvent { .init(index: i, pressed: pressed) }
    private func pulse(_ entries: [KeyEntry]) -> [GestureTransition] { [.begin(index: 100, entries: entries), .end(index: 100)] }

    // REQ-6
    func testCleanModifierTapIsDeferredUntilUpAndHoldStartsOnlyAtThreshold() {
        var r = router()
        XCTAssertEqual(r.receive(event(true), at: 0), [])
        XCTAssertEqual(r.receive(event(false), at: 0.1), pulse(single))
        XCTAssertEqual(r.receive(event(true), at: 1), [])
        XCTAssertEqual(r.advance(to: 1.499), [])
        XCTAssertEqual(r.advance(to: 1.5), [.begin(index: 100, entries: single)])
        r.abort(index: 100)
        XCTAssertEqual(r.receive(event(false), at: 2), [.end(index: 100)])
        XCTAssertTrue(r.isIdle)
    }

    // REQ-6
    func testBothKeyboardTriggerKindsSelectDoubleAndLongInsteadOfSingle() {
        for chord: KeyChord in [.modifier(.rightCommand), .combination(modifiers: [], keyCode: 4)] {
            var r = router(chord, double: true, long: true)
            XCTAssertEqual(r.receive(event(true), at: 0), [])
            XCTAssertEqual(r.receive(event(false), at: 0.05), [])
            XCTAssertEqual(r.receive(event(true), at: 0.1), [])
            XCTAssertEqual(r.receive(event(false), at: 0.15), pulse(double))
            XCTAssertEqual(r.advance(to: 1), [])
            XCTAssertEqual(r.receive(event(true), at: 2), [])
            XCTAssertEqual(r.advance(to: 2.499), [])
            XCTAssertEqual(r.advance(to: 2.5), [.begin(index: 100, entries: long)])
            XCTAssertEqual(r.receive(event(false), at: 3), [.end(index: 100)])
        }
    }

    // REQ-6
    func testEachKeyboardGestureUsesItsOwnBurstCount() throws {
        var map = HostKeymap.defaultKeymap
        map.addKeyboardTrigger(.init(index: 100, chord: .combination(modifiers: [], keyCode: 7)), control:
            .init(index: 100, press: single, doublePress: double, longPress: long,
                  longPressBehavior: .burst, longPressTapCount: 4, pressBehavior: .burst, pressTapCount: 2,
                  doublePressBehavior: .burst, doublePressTapCount: 3))
        try map.validate()
        for (gesture, entries, count) in [(ControlGesture.press, single, 2), (.doublePress, double, 3), (.longPress, long, 4)] {
            var r = GestureRouter()
            _ = r.configure(map)
            var transitions = r.receive(event(true), at: 0)
            transitions += r.receive(event(false), at: gesture == .longPress ? 0.5 : 0.05)
            if gesture == .doublePress {
                transitions += r.receive(event(true), at: 0.1)
                transitions += r.receive(event(false), at: 0.15)
            }
            for i in 50...250 { transitions += r.advance(to: Double(i) / 100) }
            XCTAssertEqual(transitions, (0..<count).flatMap { _ in pulse(entries) })
        }
    }

    // REQ-7
    func testAbortDuringSecondModifierPressDropsBothPendingTapsButNotNextCleanGesture() {
        var r = router(double: true)
        XCTAssertEqual(r.receive(event(true), at: 0), [])
        XCTAssertEqual(r.receive(event(false), at: 0.05), [])
        XCTAssertEqual(r.receive(event(true), at: 0.1), [])
        r.abort(index: 100)
        XCTAssertEqual(r.advance(to: 1), [])
        XCTAssertEqual(r.receive(event(false), at: 2), [])
        XCTAssertEqual(r.receive(event(true), at: 3), [])
        XCTAssertEqual(r.receive(event(false), at: 3.1), [])
        XCTAssertEqual(r.advance(to: 4), pulse(single))
    }

    // REQ-7
    func testScopedCancellationReleasesOnlyItsSourceAndQuarantinesUntilUp() {
        for cancelKeyboard in [false, true] {
            var r = router(.combination(modifiers: [], keyCode: 7))
            let cancelled = cancelKeyboard ? 100 : 0, survivor = cancelKeyboard ? 0 : 100
            XCTAssertEqual(r.receive(event(true, 0), at: 0), [.begin(index: 0, entries: double)])
            XCTAssertEqual(r.receive(event(true), at: 0.1), [.begin(index: 100, entries: single)])
            XCTAssertEqual(r.cancel(where: cancelKeyboard ? ControlSlot.isKeyboardTrigger : ControlSlot.isDevice, quarantine: true), [.end(index: cancelled)])
            XCTAssertEqual(r.receive(event(true, cancelled), at: 0.2), [])
            XCTAssertEqual(r.receive(event(false, survivor), at: 0.3), [.end(index: survivor)])
            XCTAssertEqual(r.receive(event(false, cancelled), at: 0.4), [])
            XCTAssertEqual(r.receive(event(true, cancelled), at: 0.5), [.begin(index: cancelled, entries: cancelKeyboard ? single : double)])
        }
    }
}
