import XCTest
@testable import MolanziCore

private final class PastingDictation: DictationJob, @unchecked Sendable {
    var state = DictationState.recording
    var pastes: [DictationPaste] = []
    func finish() { state = .processing }
    func cancel() {}
    func pasted(_ paste: DictationPaste) { pastes.append(paste) }
}

private final class Flag: @unchecked Sendable { var value = false }

final class DictationEditTests: XCTestCase {
    private var time: TimeInterval = 0
    private var events: [String] = []
    private var copied: [String] = []
    private var restored = 0
    private var requests: [DictationEditRequest] = []
    private var dictation: PastingDictation?

    private func makeBridge(_ action: HostAction) -> VendorKeyBridge {
        var environment = ActionEnvironment(startDictation: { [unowned self] _ in
            let job = PastingDictation()
            dictation = job
            return job
        }, editLastDictation: { [unowned self] in requests.append($0) })
        environment.copyText = { [unowned self] in copied.append($0) }
        environment.frontmostProcess = { 1 }
        environment.stashClipboard = { [unowned self] in { self.restored += 1 } }
        let bridge = VendorKeyBridge(permissions: { (true, true) }, now: { [unowned self] in time },
                                     environment: environment) { [unowned self] entries, pressed, _ in
            for entry in entries { events.append((pressed ? "down " : "up ") + String(entry.code, radix: 16)) }
        }
        var map = HostKeymap.defaultKeymap
        map.controls[0].pressAction = action
        bridge.synchronize(configuration: map, connected: true, online: true)
        return bridge
    }

    private func click(_ bridge: VendorKeyBridge) {
        bridge.receive(.init(index: 0, pressed: true))
        bridge.receive(.init(index: 0, pressed: false))
    }

    private func advance(_ bridge: VendorKeyBridge, by seconds: TimeInterval) {
        let end = time + seconds
        while time < end - 1e-9 { time = min(end, time + 0.05); bridge.pump() }
    }

    // MARK: Coding

    func testTheActionRoundTripsAndNeedsTheSessionVersion() throws {
        let data = try JSONEncoder().encode(HostAction.editLastDictation)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"editLastDictation":{}}"#)
        XCTAssertEqual(try JSONDecoder().decode(HostAction.self, from: data), .editLastDictation)
        XCTAssertNoThrow(try HostAction.editLastDictation.validate())

        var map = HostKeymap.defaultKeymap
        map.controls[1].longPressAction = .editLastDictation
        XCTAssertEqual(map.version, 6)
        XCTAssertNoThrow(try map.validate())
        XCTAssertEqual(try HostKeymap.decode(data: JSONEncoder().encode(map)), map)
        let profile = HostProfile(name: "Fix", keymap: map)
        XCTAssertEqual(try HostProfile.decode(data: JSONEncoder().encode(profile)), profile)
    }

    func testTheActionStaysOutOfTheLibraryCombinationsAndHooks() {
        XCTAssertThrowsError(try NamedHostAction(name: "Fix", slot: 0, action: .editLastDictation).validate())
        XCTAssertThrowsError(try HostAction.combo(ActionCombo(items: [.editLastDictation])).validate())
        var map = HostKeymap.defaultKeymap
        map.controls[0].pressHooks = GestureHooks(post: .editLastDictation)
        XCTAssertThrowsError(try map.validate())
        XCTAssertTrue(HostAction.editLastDictation.needsSession)
    }

    // MARK: Replace or copy

    private let paste = DictationPaste(processID: 7, bundleIdentifier: "com.example.notes", applicationName: "Notes", text: "helo world")

    func testReplacesOnlyWhereTheTextWasPastedAndStillEndsAtTheCaret() {
        let value = "Dear team, helo world"
        let caret = value.utf16.count
        func decide(_ focus: DictationReplacement.Focus, _ paste: DictationPaste? = nil) -> DictationReplacement {
            DictationReplacement.decide(paste ?? self.paste, focus)
        }
        XCTAssertEqual(decide(.init(process: 7, sameElement: true, value: value, selection: caret..<caret, canSelect: true)),
                       .selectRange(location: 11, length: 10))
        XCTAssertEqual(decide(.init(process: 7, value: value, selection: caret..<caret)), .selectWithKeys(10))
        // Another app, another element, or a reused process number.
        XCTAssertEqual(decide(.init(process: 8, value: value, selection: caret..<caret, canSelect: true)), .copy)
        XCTAssertEqual(decide(.init(process: 7, sameElement: false, value: value, selection: caret..<caret, canSelect: true)), .copy)
        XCTAssertEqual(decide(.init(process: 7, bundleIdentifier: "com.example.other", value: value, selection: caret..<caret)), .copy)
        XCTAssertEqual(decide(.init(process: nil)), .copy)
        // The text was changed, the caret moved, or something is selected.
        XCTAssertEqual(decide(.init(process: 7, value: "Dear team, hello world", selection: 22..<22, canSelect: true)), .copy)
        XCTAssertEqual(decide(.init(process: 7, value: value, selection: 4..<4, canSelect: true)), .copy)
        XCTAssertEqual(decide(.init(process: 7, value: value, selection: 11..<caret, canSelect: true)), .copy)
        XCTAssertEqual(decide(.init(process: 7, value: value + " more", selection: caret..<caret, canSelect: true)),
                       .selectRange(location: 11, length: 10))
    }

    func testUnreadableTextIsSelectedWithKeysUnlessItIsTooLong() {
        XCTAssertEqual(DictationReplacement.decide(paste, .init(process: 7, bundleIdentifier: "com.example.notes")), .selectWithKeys(10))
        XCTAssertEqual(DictationReplacement.decide(paste, .init(process: 7, value: "only the value")), .selectWithKeys(10))
        var long = paste
        long.text = String(repeating: "a", count: DictationReplacement.maximumKeySelection + 1)
        XCTAssertEqual(DictationReplacement.decide(long, .init(process: 7)), .copy)
        XCTAssertEqual(DictationReplacement.decide(nil, .init(process: 7)), .copy)
        var empty = paste
        empty.text = ""
        XCTAssertEqual(DictationReplacement.decide(empty, .init(process: 7)), .copy)
    }

    func testCharactersAreCountedTheWayEachSelectionCountsThem() {
        var emoji = paste
        emoji.text = "ok 👍🏽"
        let value = "Reply: ok 👍🏽"
        let caret = value.utf16.count
        XCTAssertEqual(DictationReplacement.decide(emoji, .init(process: 7, value: value, selection: caret..<caret, canSelect: true)),
                       .selectRange(location: 7, length: 7))
        XCTAssertEqual(DictationReplacement.decide(emoji, .init(process: 7, value: value, selection: caret..<caret)), .selectWithKeys(4))
        XCTAssertNil(DictationReplacement.text(before: 3, length: 4, in: "abc"))
        XCTAssertNil(DictationReplacement.text(before: 1, length: 1, in: "👍"))
        XCTAssertEqual(DictationReplacement.text(before: 3, length: 2, in: "abcd"), "bc")
    }

    // MARK: Running the action

    func testAReplacementSelectsTheOldTextBackAndPastesOverIt() throws {
        let bridge = makeBridge(.editLastDictation)
        click(bridge)
        advance(bridge, by: 0.1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(events, [])
        advance(bridge, by: 5)
        XCTAssertTrue(request.answer(.replace("fixed", selectingBack: 3)))
        advance(bridge, by: 0.2)
        let select = ["down e1", "down 50", "up e1", "up 50"]
        XCTAssertEqual(Array(events.prefix(12)), select + select + select)
        XCTAssertEqual(copied, ["fixed"])
        XCTAssertEqual(Array(events.dropFirst(12)), ["down e3", "down 19", "up e3", "up 19"])
        XCTAssertEqual(restored, 0)
        advance(bridge, by: 1)
        XCTAssertEqual(restored, 1)
        XCTAssertFalse(request.answer(.done))
    }

    func testAnAlreadySelectedTextIsPastedOverAtOnce() throws {
        let bridge = makeBridge(.editLastDictation)
        click(bridge)
        advance(bridge, by: 0.1)
        try XCTUnwrap(requests.first).answer(.replace("fixed", selectingBack: 0))
        advance(bridge, by: 0.1)
        XCTAssertEqual(events, ["down e3", "down 19", "up e3", "up 19"])
    }

    func testCancellingOrCopyingTypesNothing() throws {
        let bridge = makeBridge(.editLastDictation)
        click(bridge)
        advance(bridge, by: 0.1)
        try XCTUnwrap(requests.first).answer(.done)
        advance(bridge, by: 1)
        click(bridge)
        advance(bridge, by: 0.1)
        XCTAssertEqual(requests.count, 2)
        // A configuration change ends the action, and the panel hears about it.
        let closed = Flag()
        requests[1].whenCancelled { closed.value = true }
        bridge.synchronize(configuration: .defaultKeymap, connected: true, online: true)
        advance(bridge, by: 0.1)
        XCTAssertTrue(closed.value)
        XCTAssertFalse(requests[1].answer(.replace("late", selectingBack: 1)))
        advance(bridge, by: 1)
        XCTAssertEqual(events, [])
        XCTAssertEqual(copied, [])
    }

    func testAnUnansweredEditEndsAfterItsLimit() throws {
        let bridge = makeBridge(.editLastDictation)
        click(bridge)
        advance(bridge, by: 0.1)
        let request = try XCTUnwrap(requests.first)
        advance(bridge, by: DictationEditTask.limit + 1)
        XCTAssertTrue(request.isCancelled)
    }

    func testADictationReportsWhereItPasted() throws {
        let bridge = makeBridge(.dictation(DictationPreset()))
        click(bridge); click(bridge)
        let job = try XCTUnwrap(dictation)
        job.state = .finished("hello")
        advance(bridge, by: 0.2)
        XCTAssertEqual(job.pastes.map(\.text), ["hello"])
        XCTAssertEqual(job.pastes.first?.processID, 1)
    }
}
