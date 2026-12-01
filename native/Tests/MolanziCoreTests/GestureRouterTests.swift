import XCTest
@testable import MolanziCore

final class GestureRouterTests: XCTestCase {
    private let single = [KeyEntry(code: 1)]
    private let double = [KeyEntry(code: 0x28)]
    private let long = [KeyEntry(code: 0x29)]

    private func map(double: Bool = false, long: Bool = false, behavior: LongPressBehavior = .hold) -> HostKeymap {
        HostKeymap(controls: (0..<6).map {
            ControlActionMap(index: $0, press: single,
                             doublePress: $0 < 4 && double ? self.double : nil,
                             longPress: $0 < 4 && long ? self.long : nil,
                             longPressBehavior: $0 < 4 ? behavior : .hold)
        })
    }
    private func down(_ index: Int = 0) -> VendorKeyEvent { .init(index: index, pressed: true) }
    private func up(_ index: Int = 0) -> VendorKeyEvent { .init(index: index, pressed: false) }
    private func pulse(_ action: [KeyEntry], _ index: Int = 0) -> [GestureTransition] {
        [.begin(index: index, entries: action), .end(index: index)]
    }

    func testDefaultFnBeginsImmediatelyAndStaysHeldWithoutTimeout() {
        var router = GestureRouter()
        _ = router.configure(map())
        XCTAssertEqual(router.receive(down(), at: 0), [.begin(index: 0, entries: single)])
        XCTAssertEqual(router.advance(to: 100), [])
        XCTAssertEqual(router.receive(up(), at: 101), [.end(index: 0)])
    }

    func testDuplicateDownAndUpAreIgnored() {
        var router = GestureRouter()
        _ = router.configure(map())
        _ = router.receive(down(), at: 0)
        XCTAssertEqual(router.receive(down(), at: 0.1), [])
        XCTAssertEqual(router.receive(up(), at: 0.2), [.end(index: 0)])
        XCTAssertEqual(router.receive(up(), at: 0.3), [])
    }

    func testRapidClicksWithoutDoubleActionEachBeginImmediately() {
        for index in 0..<4 {
            var router = GestureRouter()
            _ = router.configure(map())
            // Every gap is shorter than the double-press window, yet each single-press action must still press and release in turn.
            for click in 0..<5 {
                let time = Double(click) * 0.08
                XCTAssertEqual(router.receive(down(index), at: time),
                               [.begin(index: index, entries: single)])
                XCTAssertEqual(router.receive(up(index), at: time + 0.03), [.end(index: index)])
            }
            XCTAssertEqual(router.advance(to: 2), [])
        }
    }

    func testRapidClicksWithOnlyLongActionEachFireSingleThenLongStillWorks() {
        for index in 0..<4 {
            var router = GestureRouter()
            _ = router.configure(map(long: true))
            for click in 0..<5 {
                let time = Double(click) * 0.08
                XCTAssertEqual(router.receive(down(index), at: time), [])
                XCTAssertEqual(router.receive(up(index), at: time + 0.03), pulse(single, index))
            }
            XCTAssertEqual(router.receive(down(index), at: 0.4), [])
            XCTAssertEqual(router.advance(to: 1), [.begin(index: index, entries: long)])
            XCTAssertEqual(router.receive(up(index), at: 1.1), [.end(index: index)])
            XCTAssertEqual(router.advance(to: 2), [])
        }
    }

    func testSingleWaitsFromFirstReleaseAndFiresAtExactDeadline() {
        var router = GestureRouter()
        _ = router.configure(map(double: true))
        XCTAssertEqual(router.receive(down(), at: 0), [])
        XCTAssertEqual(router.receive(up(), at: 0.1), [])
        XCTAssertEqual(router.advance(to: 0.349), [])
        XCTAssertEqual(router.advance(to: 0.35), pulse(single))
        XCTAssertEqual(router.advance(to: 10), [])
    }

    func testDoubleOnlyFiresOnSecondReleaseAndSuppressesSingle() {
        var router = GestureRouter()
        _ = router.configure(map(double: true))
        _ = router.receive(down(), at: 0)
        _ = router.receive(up(), at: 0.1)
        XCTAssertEqual(router.receive(down(), at: 0.2), [])
        XCTAssertEqual(router.advance(to: 2), [])
        XCTAssertEqual(router.receive(up(), at: 3), pulse(double))
        XCTAssertEqual(router.advance(to: 4), [])
    }

    func testSecondDownAtDeadlineStartsNewSequenceAfterFirstSingle() {
        var router = GestureRouter()
        _ = router.configure(map(double: true))
        _ = router.receive(down(), at: 0)
        _ = router.receive(up(), at: 0.25)
        XCTAssertEqual(router.receive(down(), at: 0.5), pulse(single))
        XCTAssertEqual(router.receive(up(), at: 0.75), [])
        XCTAssertEqual(router.advance(to: 1), pulse(single))
    }

    func testLongBeginsAtThresholdAndStaysHeldUntilRelease() {
        var router = GestureRouter()
        _ = router.configure(map(double: true, long: true))
        _ = router.receive(down(), at: 0)
        XCTAssertEqual(router.advance(to: 0.499), [])
        XCTAssertEqual(router.advance(to: 0.5), [.begin(index: 0, entries: long)])
        XCTAssertEqual(router.advance(to: 10), [])
        XCTAssertEqual(router.receive(up(), at: 11), [.end(index: 0)])
        XCTAssertEqual(router.advance(to: 12), [])
    }

    func testReleaseExactlyAtLongThresholdIsLongPulse() {
        var router = GestureRouter()
        _ = router.configure(map(long: true))
        _ = router.receive(down(), at: 0)
        XCTAssertEqual(router.receive(up(), at: 0.5), pulse(long))
    }

    func testShortPressWithOnlyLongAlternativeFiresSingleAtRelease() {
        var router = GestureRouter()
        _ = router.configure(map(long: true))
        _ = router.receive(down(), at: 0)
        XCTAssertEqual(router.receive(up(), at: 0.499), pulse(single))
        XCTAssertEqual(router.advance(to: 2), [])
    }

    func testSecondLongWinsAndCancelsFirstSingleAndDouble() {
        var router = GestureRouter()
        _ = router.configure(map(double: true, long: true))
        _ = router.receive(down(), at: 0)
        _ = router.receive(up(), at: 0.125)
        _ = router.receive(down(), at: 0.25)
        XCTAssertEqual(router.advance(to: 0.75), [.begin(index: 0, entries: long)])
        XCTAssertEqual(router.receive(up(), at: 0.8), [.end(index: 0)])
        XCTAssertEqual(router.advance(to: 2), [])
    }

    func testDuplicateSecondDownDoesNotRestartLongClock() {
        var router = GestureRouter()
        _ = router.configure(map(double: true, long: true))
        _ = router.receive(down(), at: 0)
        _ = router.receive(up(), at: 0.125)
        _ = router.receive(down(), at: 0.25)
        XCTAssertEqual(router.receive(down(), at: 0.7), [])
        XCTAssertEqual(router.advance(to: 0.75), [.begin(index: 0, entries: long)])
    }

    func testRotationAlwaysPulsesAndDoesNotWaitForUp() {
        var router = GestureRouter()
        _ = router.configure(map(double: true, long: true))
        XCTAssertEqual(router.receive(down(4), at: 0), pulse(single, 4))
        XCTAssertEqual(router.receive(down(4), at: 0.001), pulse(single, 4))
        XCTAssertEqual(router.receive(up(4), at: 0.002), [])
        XCTAssertEqual(router.receive(down(5), at: 0.003), pulse(single, 5))
    }

    func testCancellationNeverFlushesExpiredSingleOrStartsPendingLong() {
        var router = GestureRouter()
        _ = router.configure(map(double: true, long: true))
        _ = router.receive(down(), at: 0)
        _ = router.receive(up(), at: 0.1)
        _ = router.receive(down(1), at: 0.1)
        XCTAssertEqual(router.cancel(), [])
        XCTAssertEqual(router.advance(to: 100), [])
    }

    func testConfigurationChangeReleasesHeldAndQuarantinesUntilUp() {
        var router = GestureRouter()
        _ = router.configure(map())
        _ = router.receive(down(), at: 0)
        var updated = map()
        updated.controls[0].press = double
        XCTAssertEqual(router.configure(updated), [.end(index: 0)])
        XCTAssertEqual(router.receive(down(), at: 1), [])
        XCTAssertEqual(router.receive(up(), at: 2), [])
        XCTAssertEqual(router.receive(down(), at: 3), [.begin(index: 0, entries: double)])
    }

    func testSuspendedPhysicalDownRequiresUpBeforeReactivation() {
        var router = GestureRouter()
        _ = router.configure(map())
        router.observeWhileSuspended(down())
        XCTAssertEqual(router.receive(down(), at: 1), [])
        XCTAssertEqual(router.receive(up(), at: 2), [])
        XCTAssertEqual(router.receive(down(), at: 3), [.begin(index: 0, entries: single)])
    }

    func testDisconnectResetsOldPhysicalGenerationAndRotationsAreNeverQuarantined() {
        var router = GestureRouter()
        _ = router.configure(map())
        _ = router.receive(down(), at: 0)
        _ = router.cancel(quarantine: false)
        XCTAssertEqual(router.receive(down(), at: 1), [.begin(index: 0, entries: single)])
        _ = router.cancel()
        XCTAssertEqual(router.receive(down(4), at: 2), pulse(single, 4))
    }

    func testControlsHaveIndependentTimersAndClockNeverReopensWindow() {
        var router = GestureRouter()
        _ = router.configure(map(double: true))
        _ = router.receive(down(), at: 0)
        _ = router.receive(up(), at: 0.1)
        _ = router.receive(down(1), at: 0.2)
        _ = router.receive(up(1), at: 0.3)
        XCTAssertEqual(router.advance(to: 0.35), pulse(single))
        XCTAssertEqual(router.advance(to: 0.2), [])
        XCTAssertEqual(router.advance(to: 0.55), pulse(single, 1))
    }

    func testTransportPumpAdvancesTimersWithoutAnotherKeyOrQueryReply() throws {
        var time = 0.0
        var actions: [(UInt8, Bool)] = []
        let bridge = VendorKeyBridge(permissions: { (true, true) }, now: { time }, emit: { entries, down, _ in
            actions += entries.map { ($0.code, down) }
        })
        bridge.synchronize(configuration: map(long: true), connected: true, online: true)
        let transport = MacHIDTransport()
        transport.onKeyEvent = { bridge.receive($0) }
        transport.onPump = { bridge.pump() }
        transport.receiveDecodedFrame([0x8b, 0x10, 0, 1, 0])
        XCTAssertTrue(actions.isEmpty)
        time = 0.5
        try transport.pump(for: 0)
        XCTAssertEqual(actions.map(\.0), [0x29])
        XCTAssertEqual(actions.map(\.1), [true])
        transport.receiveDecodedFrame([0x8b, 0x10, 0, 0, 0])
        XCTAssertEqual(actions.map(\.1), [true, false])
    }
    func testNewActionsWaitUntilTheHeldControlIsReleased() {
        var time = 0.0
        var actions: [(UInt8, Bool)] = []
        let bridge = VendorKeyBridge(permissions: { (true, true) }, now: { time }, emit: { entries, down, _ in
            actions += entries.map { ($0.code, down) }
        })
        let original = HostKeymap.defaultKeymap
        var other = original
        other.controls[2].press = [KeyEntry(code: 0x04)]
        bridge.synchronize(configuration: original, connected: true, online: true)
        bridge.receive(.init(index: 2, pressed: true))
        bridge.synchronize(configuration: other, connected: true, online: true, waitForIdle: true)
        XCTAssertEqual(bridge.activeConfiguration, original)
        time = 0.1
        bridge.receive(.init(index: 2, pressed: false))
        bridge.pump()
        XCTAssertEqual(bridge.activeConfiguration, other)
        time = 1
        bridge.receive(.init(index: 2, pressed: true))
        bridge.receive(.init(index: 2, pressed: false))
        XCTAssertEqual(actions.map(\.0), [0x29, 0x29, 0x04, 0x04])
    }

    func testPausedBridgeIgnoresControlsAndStaysActive() {
        var actions: [UInt8] = []
        let bridge = VendorKeyBridge(permissions: { (true, true) }, now: { 0 }, emit: { entries, _, _ in actions += entries.map(\.code) })
        bridge.synchronize(configuration: .defaultKeymap, connected: true, online: true)
        bridge.paused = true
        bridge.receive(.init(index: 2, pressed: true))
        bridge.receive(.init(index: 2, pressed: false))
        XCTAssertTrue(actions.isEmpty)
        XCTAssertTrue(bridge.status.active)
        bridge.paused = false
        bridge.receive(.init(index: 2, pressed: true))
        XCTAssertEqual(actions, [0x29])
    }

    func testTapLongPressPulsesOnceAndIgnoresTimersDuplicatesAndRelease() {
        for index in 0..<4 {
            var router = GestureRouter()
            _ = router.configure(map(double: true, long: true, behavior: .tap))
            XCTAssertEqual(router.receive(down(index), at: 0), [])
            XCTAssertEqual(router.advance(to: 0.499), [])
            XCTAssertEqual(router.advance(to: 0.5), pulse(long, index))
            XCTAssertEqual(router.receive(down(index), at: 0.6), [])
            XCTAssertEqual(router.advance(to: 10), [])
            XCTAssertEqual(router.receive(up(index), at: 11), [])
            XCTAssertEqual(router.receive(up(index), at: 12), [])
            XCTAssertEqual(router.advance(to: 13), [])
            XCTAssertEqual(router.receive(down(index), at: 14), [])
            XCTAssertEqual(router.receive(up(index), at: 14.5), pulse(long, index))
        }
    }

    func testSecondTapLongPressSuppressesBothPendingSingleAndDouble() {
        var router = GestureRouter()
        _ = router.configure(map(double: true, long: true, behavior: .tap))
        _ = router.receive(down(), at: 0)
        _ = router.receive(up(), at: 0.125)
        _ = router.receive(down(), at: 0.25)
        XCTAssertEqual(router.advance(to: 0.75), pulse(long))
        XCTAssertEqual(router.receive(up(), at: 0.8), [])
        XCTAssertEqual(router.advance(to: 2), [])
    }

    func testTapLongPressStillAllowsShortPrimaryAndDoubleActions() {
        var router = GestureRouter()
        _ = router.configure(map(long: true, behavior: .tap))
        _ = router.receive(down(), at: 0)
        XCTAssertEqual(router.receive(up(), at: 0.499), pulse(single))
        _ = router.configure(map(double: true, long: true, behavior: .tap))
        _ = router.receive(down(), at: 1)
        _ = router.receive(up(), at: 1.125)
        _ = router.receive(down(), at: 1.25)
        XCTAssertEqual(router.receive(up(), at: 1.3), pulse(double))
        XCTAssertEqual(router.advance(to: 3), [])
    }

    func testCancelAndReconfigureNeverReplayCompletedOrPendingTapLongPress() {
        for fireBeforeCancel in [false, true] {
            var router = GestureRouter()
            _ = router.configure(map(double: true, long: true, behavior: .tap))
            _ = router.receive(down(), at: 0)
            if fireBeforeCancel { XCTAssertEqual(router.advance(to: 0.5), pulse(long)) }
            XCTAssertEqual(router.cancel(), [])
            XCTAssertEqual(router.advance(to: 1), [])
            XCTAssertEqual(router.configure(map(double: true, long: true)), [])
            XCTAssertEqual(router.receive(down(), at: 2), [])
            XCTAssertEqual(router.receive(up(), at: 3), [])
            XCTAssertEqual(router.receive(down(), at: 4), [])
            XCTAssertEqual(router.advance(to: 4.5), [.begin(index: 0, entries: long)])
            XCTAssertEqual(router.configure(map(double: true, long: true, behavior: .tap)), [.end(index: 0)])
            XCTAssertEqual(router.receive(up(), at: 5), [])
        }
    }

}
