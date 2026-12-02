import CoreGraphics
import XCTest
@testable import MolanziCore

private final class FakeDictation: DictationJob, @unchecked Sendable {
    var state = DictationState.recording
    var finished = 0
    var cancelled = 0
    func finish() { finished += 1; state = .processing }
    func cancel() { cancelled += 1 }
}

final class ActionSessionTests: XCTestCase {
    private var time: TimeInterval = 0
    private var online = true
    private var events: [String] = []
    private var handles: [String: CommandHandle] = [:]
    private var autoFinish: Int32?
    private var dictation: FakeDictation?
    private var copied: [String] = []
    private var frontmost: pid_t = 1
    private var environmentStash: () -> (() -> Void) = { {} }
    private let key = [KeyEntry(code: 0x04)]

    private func script(_ name: String) -> HostAction { .script(ScriptAction(source: name)) }

    private func makeBridge(_ map: HostKeymap) -> VendorKeyBridge {
        var environment = ActionEnvironment(startDictation: { [unowned self] _ in
            let job = FakeDictation()
            dictation = job
            events.append("record")
            return job
        })
        environment.copyText = { [unowned self] in copied.append($0) }
        environment.frontmostProcess = { [unowned self] in frontmost }
        environment.stashClipboard = { [unowned self] in environmentStash() }
        environment.commands = CommandLauncher { [unowned self] request in
            let name = request.arguments.last ?? ""
            events.append(name)
            let handle = CommandHandle()
            if let autoFinish { handle.complete(.finished(autoFinish)) }
            handle.onTerminate { [unowned self] in events.append("kill " + name) }
            handles[name] = handle
            return handle
        }
        let bridge = VendorKeyBridge(permissions: { (true, true) }, now: { [unowned self] in time },
                                     environment: environment) { [unowned self] entries, pressed, _ in
            for entry in entries { events.append((pressed ? "down " : "up ") + String(entry.code, radix: 16)) }
        }
        bridge.synchronize(configuration: map, connected: true, online: true)
        return bridge
    }

    private func press(_ bridge: VendorKeyBridge, _ index: Int = 0) { bridge.receive(.init(index: index, pressed: true)) }
    private func release(_ bridge: VendorKeyBridge, _ index: Int = 0) { bridge.receive(.init(index: index, pressed: false)) }
    private func advance(_ bridge: VendorKeyBridge, by seconds: TimeInterval, step: TimeInterval = 0.05) {
        let end = time + seconds
        while time < end - 1e-9 { time = min(end, time + step); bridge.pump() }
    }

    private func map(_ action: HostAction? = nil, behavior: LongPressBehavior = .hold, hooks: GestureHooks? = nil) -> HostKeymap {
        var map = HostKeymap.defaultKeymap
        map.controls[0].press = key
        map.controls[0].pressAction = action
        map.controls[0].pressBehavior = behavior
        map.controls[0].pressHooks = hooks
        return map
    }

    func testHoldWaitsForPreHookThenRunsPostAfterRelease() {
        let bridge = makeBridge(map(hooks: GestureHooks(pre: script("pre"), post: script("post"))))
        press(bridge)
        advance(bridge, by: 0.5)
        XCTAssertEqual(events, ["pre"])
        handles["pre"]?.complete(.finished(0))
        advance(bridge, by: 0.5)
        XCTAssertEqual(events, ["pre", "down 4"])
        release(bridge)
        XCTAssertEqual(events, ["pre", "down 4", "up 4", "post"])
    }

    func testFailedPreHookCancelsActionAndPost() {
        let bridge = makeBridge(map(hooks: GestureHooks(pre: script("pre"), post: script("post"))))
        press(bridge)
        handles["pre"]?.complete(.finished(3))
        advance(bridge, by: 0.2)
        release(bridge)
        XCTAssertEqual(events, ["pre"])
        XCTAssertEqual(bridge.status.error, "The before action failed, so the main action was cancelled: The command failed with exit code: 3")
    }

    func testPreHookTimesOutAfterFiveSecondsAndIsKilled() {
        let bridge = makeBridge(map(hooks: GestureHooks(pre: script("pre"))))
        press(bridge)
        advance(bridge, by: 4.9)
        XCTAssertEqual(events, ["pre"])
        advance(bridge, by: 0.2)
        XCTAssertEqual(events, ["pre", "kill pre"])
        release(bridge)
        XCTAssertEqual(events, ["pre", "kill pre"])
    }

    func testReleaseDuringPreHookCancelsActionButStillCleansUp() {
        let bridge = makeBridge(map(hooks: GestureHooks(pre: script("pre"), post: script("post"))))
        press(bridge)
        release(bridge)
        XCTAssertEqual(events, ["pre"])
        handles["pre"]?.complete(.finished(0))
        advance(bridge, by: 0.1)
        XCTAssertEqual(events, ["pre", "post"])
    }

    func testDisconnectReleasesKeyAndRunsPostOnce() {
        let bridge = makeBridge(map(hooks: GestureHooks(pre: nil, post: script("post"))))
        press(bridge)
        XCTAssertEqual(events, ["down 4"])
        bridge.synchronize(configuration: map(hooks: GestureHooks(pre: nil, post: script("post"))), connected: false, online: false)
        advance(bridge, by: 0.3)
        XCTAssertEqual(events, ["down 4", "up 4", "post"])
    }

    func testCloseStartsPostHook() {
        let bridge = makeBridge(map(hooks: GestureHooks(pre: nil, post: script("post"))))
        press(bridge)
        bridge.close()
        XCTAssertEqual(events, ["down 4", "up 4", "post"])
    }

    func testRepeatRunsUntilTheSecondClickThenPost() {
        let bridge = makeBridge(map(behavior: .repeatWhileHeld, hooks: GestureHooks(pre: nil, post: script("post"))))
        click(bridge)
        advance(bridge, by: 1, step: 0.01)
        let downs = events.filter { $0 == "down 4" }.count
        XCTAssertGreaterThan(downs, 5)
        click(bridge)
        advance(bridge, by: 0.2, step: 0.01)
        XCTAssertEqual(events.last, "post")
        XCTAssertEqual(events.filter { $0 == "down 4" }.count, events.filter { $0 == "up 4" }.count)
        let settled = events
        advance(bridge, by: 1, step: 0.01)
        XCTAssertEqual(events, settled)
    }

    func testRepeatWithoutHooksAndOnLongPressStopsOnRelease() {
        var configuration = map()
        configuration.controls[0].longPress = [KeyEntry(code: 0x05)]
        configuration.controls[0].longPressBehavior = .repeatWhileHeld
        let bridge = makeBridge(configuration)
        press(bridge)
        advance(bridge, by: 1.2, step: 0.01)
        XCTAssertGreaterThan(events.filter { $0 == "down 5" }.count, 2)
        release(bridge)
        advance(bridge, by: 0.2, step: 0.01)
        let settled = events
        advance(bridge, by: 1, step: 0.01)
        XCTAssertEqual(events, settled)
        XCTAssertFalse(events.contains("down 4"))
        XCTAssertEqual(events.last, "up 5")
    }

    func testRepeatedScriptFinishesCurrentRunBeforePost() {
        let bridge = makeBridge(map(script("work"), behavior: .repeatWhileHeld, hooks: GestureHooks(post: script("post"))))
        click(bridge)
        click(bridge)
        advance(bridge, by: 0.2)
        XCTAssertEqual(events, ["work"])
        handles["work"]?.complete(.finished(0))
        advance(bridge, by: 0.2)
        XCTAssertEqual(events, ["work", "post"])
    }

    func testDoublePressTogglesRepeatAndDisconnectStopsIt() {
        var configuration = HostKeymap.defaultKeymap
        configuration.controls[0].doublePress = [KeyEntry(code: 0x05)]
        configuration.controls[0].doublePressBehavior = .repeatWhileHeld
        XCTAssertNoThrow(try configuration.validate())
        let bridge = makeBridge(configuration)
        func double() { click(bridge); time += 0.1; click(bridge) }
        double()
        advance(bridge, by: 1, step: 0.01)
        XCTAssertGreaterThan(events.filter { $0 == "down 5" }.count, 3)
        double()
        advance(bridge, by: 0.5, step: 0.01)
        let settled = events
        advance(bridge, by: 1, step: 0.01)
        XCTAssertEqual(events, settled)
        double()
        advance(bridge, by: 0.5, step: 0.01)
        bridge.synchronize(configuration: configuration, connected: false, online: false)
        XCTAssertEqual(events.filter { $0 == "down 5" }.count, events.filter { $0 == "up 5" }.count)
        let stopped = events
        advance(bridge, by: 1, step: 0.01)
        XCTAssertEqual(events, stopped)
    }

    func testKeyboardHooksUseTheirTapCounts() throws {
        let hooks = GestureHooks(pre: .keyboard([KeyEntry(code: 0x05)]), post: .keyboard([KeyEntry(code: 0x06)]), preTapCount: 2, postTapCount: 3)
        let configuration = map(hooks: hooks)
        try configuration.validate()
        XCTAssertEqual(try JSONDecoder().decode(HostKeymap.self, from: JSONEncoder().encode(configuration)).controls[0].pressHooks, hooks)
        let bridge = makeBridge(configuration)
        press(bridge)
        advance(bridge, by: 1, step: 0.01)
        XCTAssertEqual(events, ["down 5", "up 5", "down 5", "up 5", "down 4"])
        release(bridge)
        advance(bridge, by: 1, step: 0.01)
        XCTAssertEqual(Array(events.dropFirst(5)), ["up 4", "down 6", "up 6", "down 6", "up 6", "down 6", "up 6"])
        for (action, count) in [(HostAction.keyboard(key), 21), (HostAction.keyboard(key), 1), (script("x"), 2)] {
            XCTAssertThrowsError(try map(hooks: GestureHooks(pre: action, preTapCount: count)).validate())
        }
    }

    func testDoublePressAndKnobRunHooksAroundOneAction() {
        autoFinish = 0
        var configuration = HostKeymap.defaultKeymap
        configuration.controls[0].doublePress = key
        configuration.controls[0].doublePressHooks = GestureHooks(pre: script("pre"), post: script("post"))
        configuration.controls[4].press = key
        configuration.controls[4].pressHooks = GestureHooks(pre: script("a"), post: script("b"))
        let bridge = makeBridge(configuration)
        press(bridge); release(bridge)
        time = 0.1
        press(bridge); release(bridge)
        advance(bridge, by: 0.5)
        XCTAssertEqual(events, ["pre", "down 4", "up 4", "post"])
        events = []
        press(bridge, 4)
        advance(bridge, by: 0.5)
        XCTAssertEqual(events, ["a", "down 4", "up 4", "b"])
    }

    func testSequenceRunsOneByOneAndStopsOnFailure() {
        let combo = HostAction.combo(ActionCombo(mode: .sequence, items: [script("one"), script("two"), script("three")]))
        let bridge = makeBridge(map(combo))
        press(bridge)
        XCTAssertEqual(events, ["one"])
        handles["one"]?.complete(.finished(0))
        advance(bridge, by: 0.1)
        XCTAssertEqual(events, ["one", "two"])
        handles["two"]?.complete(.finished(1))
        advance(bridge, by: 0.1)
        XCTAssertEqual(events, ["one", "two"])
    }

    func testParallelStartsEverythingAndWaitsForAllBeforePost() {
        let combo = HostAction.combo(ActionCombo(mode: .parallel, items: [script("one"), .keyboard(key), script("two")]))
        let bridge = makeBridge(map(combo, hooks: GestureHooks(post: script("post"))))
        press(bridge)
        release(bridge)
        XCTAssertEqual(events, ["one", "down 4", "two"])
        handles["one"]?.complete(.finished(1))
        advance(bridge, by: 0.2)
        XCTAssertFalse(events.contains("post"))
        handles["two"]?.complete(.finished(0))
        advance(bridge, by: 0.1)
        XCTAssertEqual(events, ["one", "down 4", "two", "up 4", "post"])
    }

    func testCombinationResolvesLibraryMembersAndWorksAsHook() throws {
        let member = NamedHostAction(name: "A", slot: 0, action: script("member"))
        let group = NamedHostAction(name: "G", slot: 0, action: .combo(ActionCombo(items: [.library(member.id), script("inline")])))
        var configuration = map(hooks: GestureHooks(pre: .library(group.id)))
        configuration.actionLibrary = [member, group]
        try configuration.validate()
        XCTAssertEqual(try HostKeymap.decode(data: JSONEncoder().encode(configuration)), configuration)
        autoFinish = 0
        let bridge = makeBridge(configuration)
        press(bridge)
        advance(bridge, by: 0.2)
        XCTAssertEqual(events, ["member", "inline", "down 4"])
        configuration.actionLibrary.removeFirst()
        XCTAssertThrowsError(try configuration.validate())
    }

    func testShortcutUsesIdentifierAndUnapprovedActionsNeverLaunch() {
        let identifier = UUID().uuidString
        let bridge = makeBridge(map(.shortcut(ShortcutTarget(identifier: identifier, name: "Focus"))))
        press(bridge)
        XCTAssertEqual(events, [identifier])
        events = []
        let blocked = map(script("rm")).settingApproval(false)
        let other = makeBridge(blocked)
        press(other)
        XCTAssertEqual(events, [])
        XCTAssertEqual(other.status.error, HostActionError.notApproved.localizedDescription)
    }

    func testApprovalCoversHooksLayersAndCombinations() {
        var configuration = map(.combo(ActionCombo(items: [script("a")])), hooks: GestureHooks(pre: script("b")))
        configuration.layers = [HostLayer(id: 1, controls: [ControlActionMap(index: 1, press: [], pressAction: script("c"))])]
        configuration.actionLibrary = [NamedHostAction(name: "d", slot: 0, action: .shortcut(ShortcutTarget(name: "d")))]
        XCTAssertEqual(configuration.executableActions.count, 4)
        let blocked = configuration.settingApproval(false)
        XCTAssertNotEqual(blocked, configuration)
        XCTAssertEqual(blocked.settingApproval(true), configuration)
        XCTAssertFalse(String(data: try! JSONEncoder().encode(blocked), encoding: .utf8)!.contains("\"approved\":true"))
    }

    func testValidationRejectsUnsafeOrNestedActions() {
        XCTAssertThrowsError(try HostAction.script(ScriptAction(source: "  ")).validate())
        XCTAssertThrowsError(try HostAction.script(ScriptAction(source: "a", timeout: 0)).validate())
        XCTAssertThrowsError(try HostAction.shortcut(ShortcutTarget(name: "--help")).validate())
        XCTAssertThrowsError(try HostAction.combo(ActionCombo(items: [])).validate())
        XCTAssertThrowsError(try HostAction.combo(ActionCombo(items: [.combo(ActionCombo(items: [script("a")]))])).validate())
        XCTAssertThrowsError(try HostAction.combo(ActionCombo(items: [.momentaryLayer(1)])).validate())
        XCTAssertThrowsError(try map(.momentaryLayer(1), hooks: GestureHooks(pre: script("a"))).validate())
        XCTAssertThrowsError(try map(hooks: GestureHooks(pre: .dictation(DictationPreset()))).validate())
        var knob = HostKeymap.defaultKeymap
        knob.controls[4].pressBehavior = .repeatWhileHeld
        XCTAssertThrowsError(try knob.validate())
        for url in ["http://example.com", "https://user:pw@example.com", "file:///tmp", ""] {
            XCTAssertThrowsError(try DictationPreset(textProvider: .custom, textModel: "m", baseURL: url).validate(), url)
        }
        XCTAssertNoThrow(try DictationPreset(textProvider: .custom, textModel: "m", baseURL: "http://localhost:11434/v1").validate())
    }

    func testVersionSixIsOnlyUsedByNewFeatures() {
        XCTAssertEqual(HostKeymap.defaultKeymap.version, 1)
        XCTAssertEqual(map(behavior: .repeatWhileHeld).version, 6)
        XCTAssertEqual(map(hooks: GestureHooks(pre: script("a"))).version, 6)
        XCTAssertEqual(map(script("a")).version, 6)
    }

    private func click(_ bridge: VendorKeyBridge) { press(bridge); release(bridge) }

    func testClickTogglesDictationAndAfterWaitsForTheText() {
        let bridge = makeBridge(map(.dictation(DictationPreset()), hooks: GestureHooks(post: .keyboard([KeyEntry(code: 0x15)]))))
        click(bridge)
        advance(bridge, by: 2)
        XCTAssertEqual(events, ["record"])
        XCTAssertEqual(dictation?.finished, 0)
        click(bridge)
        XCTAssertEqual(dictation?.finished, 1)
        advance(bridge, by: 3)
        XCTAssertEqual(events, ["record"])
        dictation?.state = .finished(" hello ")
        advance(bridge, by: 1)
        XCTAssertEqual(copied, ["hello"])
        XCTAssertEqual(events, ["record", "down e3", "down 19", "up e3", "up 19", "down 15", "up 15"])
        click(bridge)
        XCTAssertEqual(events.last, "record")
    }

    func testLongPressHoldsToTalk() {
        var configuration = HostKeymap.defaultKeymap
        configuration.controls[0].longPressAction = .dictation(DictationPreset(pastes: false))
        let bridge = makeBridge(configuration)
        press(bridge)
        advance(bridge, by: 1)
        XCTAssertEqual(events, ["record"])
        release(bridge)
        XCTAssertEqual(dictation?.finished, 1)
    }

    func testTypedAfterIsSkippedWhenTheTextMissedItsTarget() {
        let typed = GestureHooks(post: .keyboard([KeyEntry(code: 0x15)]))
        let bridge = makeBridge(map(.dictation(DictationPreset()), hooks: typed))
        click(bridge); click(bridge)
        frontmost = 2
        dictation?.state = .finished("text")
        advance(bridge, by: 1)
        click(bridge); click(bridge)
        dictation?.state = .failed("x")
        advance(bridge, by: 1)
        XCTAssertEqual(events, ["record", "record"])
        // A command still runs, and keys that undo a before action still run.
        bridge.synchronize(configuration: map(.dictation(DictationPreset()), hooks: GestureHooks(post: script("post"))), connected: true, online: true)
        click(bridge); click(bridge)
        dictation?.state = .failed("x")
        advance(bridge, by: 1)
        XCTAssertEqual(events, ["record", "record", "record", "post"])
        bridge.synchronize(configuration: map(.dictation(DictationPreset()), hooks: GestureHooks(pre: .keyboard(key), post: .keyboard(key))),
                           connected: true, online: true)
        events = []
        click(bridge)
        advance(bridge, by: 1)
        click(bridge)
        dictation?.state = .failed("x")
        advance(bridge, by: 1)
        XCTAssertEqual(events, ["down 4", "up 4", "record", "down 4", "up 4"])
    }

    func testReleasingTheLayerKeepsTheStoppingClick() {
        var configuration = HostKeymap.defaultKeymap
        configuration.controls[1].pressAction = .momentaryLayer(1)
        configuration.controls[0].pressAction = .keyboard(key)
        var top = configuration.controls[0]
        top.pressAction = .dictation(DictationPreset(pastes: false))
        configuration.layers = [HostLayer(id: 1, controls: [top])]
        let bridge = makeBridge(configuration)
        press(bridge, 1)
        click(bridge)
        release(bridge, 1)
        XCTAssertEqual(events, ["record"])
        click(bridge)
        XCTAssertEqual(dictation?.finished, 1)
        XCTAssertEqual(events, ["record"])
        dictation?.state = .finished("text")
        advance(bridge, by: 0.5)
        click(bridge)
        advance(bridge, by: 0.5)
        XCTAssertEqual(events, ["record", "down 4", "up 4"])
    }

    func testDictationOnlyCopiesWhenApplicationChangedOrClipboardMode() {
        let bridge = makeBridge(map(.dictation(DictationPreset())))
        click(bridge); click(bridge)
        frontmost = 2
        dictation?.state = .finished("text")
        advance(bridge, by: 0.2)
        XCTAssertEqual(copied, ["text"])
        XCTAssertEqual(events, ["record"])
        frontmost = 1
        bridge.synchronize(configuration: map(.dictation(DictationPreset(pastes: false))), connected: true, online: true)
        click(bridge); click(bridge)
        dictation?.state = .finished("again")
        advance(bridge, by: 0.2)
        XCTAssertEqual(copied, ["text", "again"])
        XCTAssertEqual(events, ["record", "record"])
    }

    func testPasteWithoutCopyRestoresTheClipboardAfterPasting() {
        var restored = 0
        environmentStash = { { restored += 1 } }
        let bridge = makeBridge(map(.dictation(DictationPreset(copies: false))))
        click(bridge); click(bridge)
        dictation?.state = .finished("text")
        advance(bridge, by: 0.2)
        XCTAssertEqual(events, ["record", "down e3", "down 19", "up e3", "up 19"])
        XCTAssertEqual(restored, 0)
        advance(bridge, by: 1)
        XCTAssertEqual(restored, 1)
        click(bridge); click(bridge)
        frontmost = 2
        dictation?.state = .finished("kept")
        advance(bridge, by: 1)
        XCTAssertEqual(copied.last, "kept")
        XCTAssertEqual(restored, 1)
    }

    func testEveryDictationProblemIsNamed() {
        func problems(_ preset: DictationPreset) -> [DictationProblem] { preset.problems }
        XCTAssertEqual(problems(DictationPreset()), [])
        XCTAssertEqual(problems(DictationPreset(instructions: String(repeating: "a", count: 12_000))), [])
        XCTAssertEqual(problems(DictationPreset(instructions: String(repeating: "a", count: 32_001))), [.instructionsTooLong(32_001)])
        XCTAssertEqual(problems(DictationPreset(speechModel: " ", textProvider: .openAI)), [.speechModel, .textModel])
        XCTAssertEqual(problems(DictationPreset(textProvider: .custom, textModel: "m")), [.address])
        // The address belongs to the custom provider only.
        XCTAssertEqual(problems(DictationPreset(textProvider: .openAI, textModel: "m", baseURL: "nonsense")), [])
        XCTAssertEqual(problems(DictationPreset(pastes: false, copies: false)), [.noOutput])
        XCTAssertEqual(problems(DictationPreset(dictionary: (0...100).map(String.init))), [.tooManyTerms(101)])
        XCTAssertThrowsError(try DictationPreset(speechModel: "").validate()) {
            XCTAssertEqual($0.localizedDescription, "Choose a speech model.")
        }
    }

    func testPresetsSavedWithASingleOutputStillLoad() throws {
        for (output, pastes) in [("paste", true), ("clipboard", false)] {
            let json = #"{"speechProvider":"google","speechModel":"m","textModel":"","instructions":"","baseURL":"","output":"\#(output)"}"#
            let preset = try JSONDecoder().decode(DictationPreset.self, from: Data(json.utf8))
            XCTAssertEqual(preset, DictationPreset(speechProvider: .google, speechModel: "m", pastes: pastes))
        }
        let full = DictationPreset(textProvider: .openAI, textModel: "m", pastes: false, effort: .high,
                                   dictionary: ["Olanzi"], smartFormatting: false)
        XCTAssertEqual(try JSONDecoder().decode(DictationPreset.self, from: JSONEncoder().encode(full)), full)
    }

    func testLanguagesAreOneSettingForEveryPreset() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "languages-" + UUID().uuidString))
        XCTAssertEqual(SpokenLanguages.apply(DictationPreset(), defaults).languages, [])
        SpokenLanguages.save(["en", "uk", "xx"], defaults)
        XCTAssertEqual(SpokenLanguages.apply(DictationPreset(), defaults).languages, ["en", "uk"])
        // Presets never save them.
        let preset = SpokenLanguages.apply(DictationPreset(), defaults)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(preset), as: UTF8.self).contains("languages"))
        XCTAssertEqual(SpokenLanguages.list(["en", "pl", "uk"]), "English, Polish or Ukrainian")
    }

    func testDictionaryTextBecomesUniqueTerms() {
        XCTAssertEqual(DictationPreset.terms("Olanzi, Vibe Key\n\n Olanzi \nAU05,"), ["Olanzi", "Vibe Key", "AU05"])
    }

    func testAnyOtherKeyStopsADictationThatAClickStarted() {
        let bridge = makeBridge(map(.dictation(DictationPreset())))
        click(bridge)
        advance(bridge, by: 1)
        let before = events
        press(bridge, 2)
        XCTAssertEqual(dictation?.finished, 1)
        release(bridge, 2)
        advance(bridge, by: 1)
        // The key that stopped it does not do its own action.
        XCTAssertEqual(events, before)
        // Once stopped, the key works as usual again.
        dictation?.state = .finished("text")
        advance(bridge, by: 1)
        let delivered = events
        press(bridge, 2); release(bridge, 2)
        advance(bridge, by: 1)
        XCTAssertNotEqual(events, delivered)
    }

    func testDoublePressTogglesDictation() {
        var configuration = HostKeymap.defaultKeymap
        configuration.controls[0].doublePressAction = .dictation(DictationPreset(pastes: false))
        let bridge = makeBridge(configuration)
        func double() {
            press(bridge); release(bridge)
            time += 0.1
            press(bridge); release(bridge)
            advance(bridge, by: 0.5)
        }
        double()
        XCTAssertEqual(dictation?.finished, 0)
        double()
        XCTAssertEqual(dictation?.finished, 1)
        XCTAssertEqual(events, ["record"])
    }

    func testDictationFailureAndDisconnectCancelRecording() {
        let bridge = makeBridge(map(.dictation(DictationPreset())))
        press(bridge)
        advance(bridge, by: 0.1)
        dictation?.state = .failed("x")
        advance(bridge, by: 0.1)
        XCTAssertEqual(bridge.status.error, "Dictation failed: x")
        release(bridge)
        press(bridge)
        advance(bridge, by: 0.1)
        bridge.synchronize(configuration: map(.dictation(DictationPreset())), connected: false, online: false)
        XCTAssertEqual(dictation?.cancelled, 1)
    }

    func testShortcutListKeepsParenthesesInNames() {
        let id = UUID().uuidString
        XCTAssertEqual(ShortcutCatalog.parse("A (b) (" + id + ")\nPlain (x)\n\n"),
                       [ShortcutTarget(identifier: id, name: "A (b)"), ShortcutTarget(name: "Plain (x)")])
    }

    func testNativeLauncherReportsExitCodesAndStopsStubbornCommand() {
        func wait(_ handle: CommandHandle, _ limit: TimeInterval) {
            let end = Date().addingTimeInterval(limit)
            while handle.state == .running && Date() < end { Thread.sleep(forTimeInterval: 0.02) }
        }
        let good = CommandLauncher.native.launch(.init(executable: "/bin/zsh", arguments: ["-c", "exit 0"]))
        wait(good, 5)
        XCTAssertEqual(good.state, .finished(0))
        let bad = CommandLauncher.native.launch(.init(executable: "/bin/zsh", arguments: ["-c", "exit 7"]))
        wait(bad, 5)
        XCTAssertEqual(bad.state, .finished(7))
        XCTAssertEqual(CommandLauncher.native.launch(.init(executable: "/nonexistent", arguments: [])).state, .failed)
        let stubborn = CommandLauncher.native.launch(.init(executable: "/bin/zsh", arguments: ["-c", "trap '' TERM; while true; do :; done"]))
        Thread.sleep(forTimeInterval: 0.2)
        stubborn.terminate()
        wait(stubborn, 5)
        XCTAssertNotEqual(stubborn.state, .running)
    }
}
