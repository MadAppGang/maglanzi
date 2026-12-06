import CoreGraphics
import XCTest
@testable import MolanziCore

private final class KeyboardRecordingJob: DictationJob, @unchecked Sendable {
    var state = DictationState.recording
    var finishes = 0
    func finish() { finishes += 1; state = .processing }
    func cancel() {}
}

final class KeyboardBridgeSpecTests: XCTestCase {
    private var time = 0.0
    private var output: [Int] = [] // Positive on key down, negative on key up.
    private var jobs: [KeyboardRecordingJob] = []
    private var suppression: [CGEventFlags] = []
    private let trigger = KeyboardTrigger(index: 100, chord: .combination(modifiers: [.rightOption], keyCode: 0x0E))
    private let solo = KeyboardTrigger(index: 101, chord: .modifier(.rightCommand))

    private func map() -> HostKeymap {
        var map = HostKeymap.defaultKeymap
        map.setControl(.init(index: 0, press: [KeyEntry(code: 5)]), layer: 0)
        map.addKeyboardTrigger(trigger, control: .init(index: 100, press: [KeyEntry(code: 4)]))
        return map
    }
    private func bridge(_ map: HostKeymap, connected: Bool = false, input: Bool = true, access: Bool = true,
                        environment: ActionEnvironment = ActionEnvironment()) -> VendorKeyBridge {
        let bridge = VendorKeyBridge(permissions: { (input, access) }, now: { self.time }, environment: environment, emitSuppressing: { entries, pressed, _, suppressed in
            self.output += entries.map { (pressed ? 1 : -1) * Int($0.code) }
            self.suppression.append(suppressed)
        })
        bridge.keyboardAvailable = true
        bridge.synchronize(configuration: map, connected: connected, online: connected ? true : nil)
        return bridge
    }
    private func tick(_ bridge: VendorKeyBridge, steps: Int = 100) {
        for _ in 0..<steps { time += 0.01; bridge.pump() }
    }
    private func click(_ bridge: VendorKeyBridge) { bridge.receiveKeyboard(.press(100)); bridge.receiveKeyboard(.release(100)) }

    // REQ-7, REQ-11
    func testDisconnectEndsOnlyDeviceHoldAndKeyboardStillWorksOffline() {
        let b = bridge(map(), connected: true)
        b.receive(.init(index: 0, pressed: true))
        b.receiveKeyboard(.press(100))
        XCTAssertEqual(output, [5, 4])
        XCTAssertEqual(suppression.last, ModifierKey.rightOption.flags)
        b.closeDevice()
        XCTAssertEqual(output, [5, 4, -5])
        b.receiveKeyboard(.release(100))
        click(b)
        XCTAssertEqual(output, [5, 4, -5, -4, 4, -4])
    }

    // REQ-7
    func testDeviceAndKeyboardShareOwnershipOfAnOutputModifier() {
        var config = map()
        for i in [0, 100] { config.setControl(.init(index: i, press: [KeyEntry(code: 0xE3)]), layer: 0) }
        let b = bridge(config, connected: true)
        b.receiveKeyboard(.press(100)); b.receive(.init(index: 0, pressed: true))
        b.receiveKeyboard(.release(100))
        XCTAssertEqual(output, [0xE3])
        b.receive(.init(index: 0, pressed: false))
        XCTAssertEqual(output, [0xE3, -0xE3])
    }

    // REQ-8
    func testDeviceLayerChangesKeyboardActionAndReleaseRestoresBase() {
        var config = map()
        config.setControl(.init(index: 0, press: [], pressAction: .momentaryLayer(1)), layer: 0)
        config.setControl(.init(index: 100, press: [KeyEntry(code: 6)]), layer: 1)
        let b = bridge(config, connected: true)
        b.receive(.init(index: 0, pressed: true)); click(b)
        b.receive(.init(index: 0, pressed: false)); click(b)
        XCTAssertEqual(output, [6, -6, 4, -4])
    }

    // REQ-8, REQ-10
    func testProfileArmsAssignedChordsOnlyAfterIdleAndPauseDisarmsThem() {
        let original = map()
        var other = HostKeymap.defaultKeymap
        other.addKeyboardTrigger(solo, control: .init(index: 101, press: []))
        other.setControl(.init(index: 101, press: [KeyEntry(code: 7)]), layer: 1)
        other.addKeyboardTrigger(trigger, control: .init(index: 100, press: []))
        let b = bridge(original)
        XCTAssertEqual(b.armedTriggers, [trigger])
        b.receiveKeyboard(.press(100))
        b.synchronize(configuration: other, connected: false, online: nil, waitForIdle: true)
        XCTAssertEqual(b.armedTriggers, [trigger])
        b.receiveKeyboard(.release(100)); b.pump()
        XCTAssertEqual(output, [4, -4])
        XCTAssertEqual(b.armedTriggers, [solo])
        b.paused = true
        XCTAssertTrue(b.armedTriggers.isEmpty)
        b.paused = false
        XCTAssertEqual(b.armedTriggers, [solo])
    }

    // REQ-10
    func testEitherMissingPermissionPreventsKeyboardOutputAndExplainsWhy() {
        for (input, access) in [(true, false), (false, true)] {
            let b = bridge(map(), input: input, access: access)
            XCTAssertFalse(b.status.keyboardActive)
            XCTAssertFalse((b.status.keyboardError ?? "").isEmpty)
            click(b)
            XCTAssertEqual(output, [])
        }
    }

    // REQ-6
    func testKeyboardHoldRunsCountedBeforeAndAfterHooksInOrder() {
        var config = map()
        let hooks = GestureHooks(pre: .keyboard([KeyEntry(code: 5)]), post: .keyboard([KeyEntry(code: 6)]), preTapCount: 2, postTapCount: 3)
        config.setControl(.init(index: 100, press: [KeyEntry(code: 4)], pressHooks: hooks), layer: 0)
        let b = bridge(config)
        b.receiveKeyboard(.press(100)); tick(b)
        XCTAssertEqual(output, [5, -5, 5, -5, 4])
        b.receiveKeyboard(.release(100)); tick(b)
        XCTAssertEqual(output, [5, -5, 5, -5, 4, -4, 6, -6, 6, -6, 6, -6])
    }

    // REQ-6
    func testSecondClickStopsAutoRepeatButHeldLongRepeatStopsOnRelease() {
        for longPress in [false, true] {
            var config = map()
            if longPress {
                config.keyboardControls[0].longPress = [KeyEntry(code: 6)]
                config.keyboardControls[0].longPressBehavior = .repeatWhileHeld
            } else {
                config.keyboardControls[0].pressBehavior = .repeatWhileHeld
            }
            let b = bridge(config)
            output.removeAll()
            if longPress { b.receiveKeyboard(.press(100)) } else { click(b) }
            tick(b, steps: 150)
            let key = longPress ? 6 : 4
            XCTAssertGreaterThan(output.filter { $0 == key }.count, 1)
            if longPress { b.receiveKeyboard(.release(100)) } else { click(b) }
            tick(b)
            let settled = output
            XCTAssertEqual(settled.filter { $0 == key }.count, settled.filter { $0 == -key }.count)
            XCTAssertTrue(settled.allSatisfy { abs($0) == key })
            tick(b)
            XCTAssertEqual(output, settled)
        }
    }

    // REQ-9
    func testCombinationStopsClickDictationButAnAbortedLoneModifierDoesNot() {
        var config = map()
        config.controls[0].pressAction = .dictation(DictationPreset(pastes: false))
        config.addKeyboardTrigger(solo, control: .init(index: 101, press: [KeyEntry(code: 7)]))
        let env = ActionEnvironment(startDictation: { _ in let job = KeyboardRecordingJob(); self.jobs.append(job); return job })
        let b = bridge(config, connected: true, environment: env)
        b.receive(.init(index: 0, pressed: true)); b.receive(.init(index: 0, pressed: false)); tick(b)
        b.receiveKeyboard(.press(101)); b.receiveKeyboard(.abort(101)); b.receiveKeyboard(.release(101))
        XCTAssertEqual(jobs.map(\.finishes), [0])
        click(b); tick(b)
        XCTAssertEqual(jobs.map(\.finishes), [1])
        XCTAssertTrue(output.isEmpty)
    }

    // REQ-9
    func testLongKeyboardPressRecordsOfflineAndReleaseFinishesOnce() {
        var config = map()
        config.keyboardControls[0].longPressAction = .dictation(DictationPreset(pastes: false))
        let env = ActionEnvironment(startDictation: { _ in let job = KeyboardRecordingJob(); self.jobs.append(job); return job })
        let b = bridge(config, environment: env)
        b.receiveKeyboard(.press(100)); tick(b)
        XCTAssertEqual(jobs.map(\.finishes), [0])
        b.receiveKeyboard(.release(100)); b.receiveKeyboard(.release(100)); tick(b)
        XCTAssertEqual(jobs.map(\.finishes), [1])
        XCTAssertTrue(output.isEmpty)
    }
}
