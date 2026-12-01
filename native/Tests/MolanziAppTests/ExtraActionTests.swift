import XCTest
import MolanziCore
@testable import MolanziApp

@MainActor
final class ExtraActionTests: XCTestCase {
    private let script = HostAction.script(ScriptAction(source: "echo hi"))

    private func model(_ keymap: HostKeymap = .defaultKeymap) -> AppModel {
        let model = AppModel(demo: true)
        var snapshot = DeviceSnapshot()
        snapshot.demo = true
        snapshot.hostKeymap = keymap
        model.receive(snapshot)
        return model
    }

    func testEveryKindHasItsOwnSlotsAndLabel() async throws {
        let model = model()
        let actions: [HostAction] = [script, .shortcut(ShortcutTarget(name: "Focus")),
                                     .combo(ActionCombo(items: [.keyboard([KeyEntry(code: 4)])])), .dictation(DictationPreset())]
        for (action, prefix) in zip(actions, ["S0", "K0", "C0", "V0"]) {
            let id = try XCTUnwrap(model.saveLibraryAction(id: nil, name: "x", action: action))
            let item = try XCTUnwrap(model.libraryItems.first { $0.id == id })
            XCTAssertTrue(model.libraryItemLabel(item).hasPrefix(prefix))
            XCTAssertEqual(LibraryActionKind.all.filter { $0.includes(action) }.count, 1)
        }
        XCTAssertEqual(model.comboItems.count, 2)
    }

    func testHooksCountAsUsageAndBlockRemoval() async throws {
        let model = model()
        let id = try XCTUnwrap(model.saveLibraryAction(id: nil, name: "x", action: script))
        XCTAssertTrue(model.setHook(.library(id), post: true))
        XCTAssertEqual(model.usageCount(id), 1)
        XCTAssertFalse(model.removeLibraryAction(id))
        XCTAssertTrue(model.setHook(nil, post: true))
        XCTAssertNil(model.hooks())
        let group = try XCTUnwrap(model.saveLibraryAction(id: nil, name: "g", action: .combo(ActionCombo(items: [.library(id)]))))
        XCTAssertFalse(model.removeLibraryAction(id))
        XCTAssertTrue(model.removeLibraryAction(group))
        XCTAssertTrue(model.removeLibraryAction(id))
    }

    func testClearRemovesActionAndHooksOnEveryGesture() async throws {
        let model = model()
        let id = try XCTUnwrap(model.saveLibraryAction(id: nil, name: "x", action: script))
        for gesture in AssignmentGesture.allCases {
            model.gesture = gesture
            XCTAssertTrue(model.assign([KeyEntry(code: 4)]))
            XCTAssertTrue(model.setHook(.library(id), post: false))
            XCTAssertTrue(model.canClearAction)
            model.clearActionAndHooks()
            XCTAssertNil(model.hooks())
            XCTAssertTrue(model.isEmptyAction(0, gesture: gesture))
            XCTAssertFalse(model.canClearAction)
        }
        XCTAssertEqual(model.usageCount(id), 0)
    }

    func testClearRotationTouchesOnlySelectedControl() async throws {
        let model = model()
        model.selected = 4
        let other = model.action(5)
        model.clearActionAndHooks()
        XCTAssertTrue(model.isEmptyAction(4))
        XCTAssertEqual(model.action(5), other)
    }

    func testRepeatIsOfferedForActionsButNotDictationOrLayers() async throws {
        let model = model()
        XCTAssertTrue(model.assignAction(script))
        XCTAssertEqual(model.availableActionBehaviors, [.tap, .repeatWhileHeld])
        XCTAssertTrue(model.setActionBehavior(.repeatWhileHeld))
        XCTAssertFalse(model.setActionBehavior(.burst))
        XCTAssertTrue(model.assignAction(.momentaryLayer(1)))
        XCTAssertEqual(model.availableActionBehaviors, [])
        XCTAssertFalse(model.canUseHooks)
        XCTAssertFalse(model.setHook(script, post: false))
        XCTAssertTrue(model.assignAction(.dictation(DictationPreset())))
        XCTAssertEqual(model.availableActionBehaviors, [])
        model.gesture = .doublePress
        XCTAssertTrue(model.assignAction(script))
        XCTAssertTrue(model.setActionBehavior(.repeatWhileHeld))
        XCTAssertNil(model.toggleHint)
        XCTAssertTrue(model.assignAction(.dictation(DictationPreset())))
        XCTAssertEqual(model.toggleHint, "Double-click to start, double-click again to stop")
    }

    func testAssigningLayerDropsHooksInsteadOfFailing() async throws {
        let model = model()
        for gesture in [AssignmentGesture.press, .longPress] {
            model.gesture = gesture
            XCTAssertTrue(model.assign([KeyEntry(code: 4)]))
            XCTAssertTrue(model.setHook(script, post: false))
            XCTAssertTrue(model.assignAction(.momentaryLayer(1)), gesture.rawValue)
            XCTAssertNil(model.hooks())
            model.clearActionAndHooks()
        }
    }

    func testLayerOverrideCopiesInheritedHooks() async throws {
        let model = model()
        XCTAssertTrue(model.setHook(script, post: false))
        model.selectedLayer = 1
        XCTAssertEqual(model.hooks()?.pre, script)
        XCTAssertTrue(model.setActionBehavior(.tap))
        XCTAssertEqual(model.hooks()?.pre, script)
    }

    func testStagesAssignFromSamePaletteWithoutTouchingMainAction() async throws {
        let model = model()
        XCTAssertTrue(model.assignToStage(.keyboard([KeyEntry(code: 4)])))
        model.stage = .before
        XCTAssertTrue(model.assignToStage(.keyboard([KeyEntry(code: 5)])))
        XCTAssertEqual(model.stageBehaviors, [.tap, .burst])
        XCTAssertTrue(model.setStageBehavior(.burst))
        XCTAssertTrue(model.setStageTapCount(3))
        XCTAssertFalse(model.setStageBehavior(.hold))
        model.stage = .after
        XCTAssertTrue(model.assignToStage(script))
        XCTAssertEqual(model.stageBehaviors, [])
        XCTAssertEqual(model.assignedAction(0), .keyboard([KeyEntry(code: 4)]))
        XCTAssertEqual(model.hooks(), GestureHooks(pre: .keyboard([KeyEntry(code: 5)]), post: script, preTapCount: 3))
        model.clearStage()
        XCTAssertEqual(model.hooks(), GestureHooks(pre: .keyboard([KeyEntry(code: 5)]), preTapCount: 3))
        model.stage = .before
        XCTAssertTrue(model.assignToStage(script))
        XCTAssertNil(model.hooks()?.preTapCount)
        model.clearStage()
        XCTAssertNil(model.hooks())
        XCTAssertEqual(model.assignedAction(0), .keyboard([KeyEntry(code: 4)]))
    }

    func testStageResetsOnSelectionAndRejectsLayersAndDictation() async throws {
        let model = model()
        model.stage = .before
        XCTAssertFalse(model.stageAccepts(.momentaryLayer(1)))
        XCTAssertFalse(model.stageAccepts(.dictation(DictationPreset())))
        XCTAssertFalse(model.assignToStage(.dictation(DictationPreset())))
        model.selected = 1
        XCTAssertEqual(model.stage, .main)
        model.stage = .after
        model.gesture = .doublePress
        XCTAssertEqual(model.stage, .main)
        // Before and after actions cannot be edited without a main action.
        model.stage = .before
        XCTAssertEqual(model.activeStage, .main)
    }

    func testNoActionKeyAndInheritanceDropHooks() async throws {
        let model = model()
        for gesture in AssignmentGesture.allCases {
            model.gesture = gesture
            XCTAssertTrue(model.assign([KeyEntry(code: 4)]))
            XCTAssertTrue(model.setHook(script, post: true))
            model.clearAction()
            XCTAssertNil(model.hooks())
        }
        model.selectedLayer = 1
        XCTAssertTrue(model.assign([KeyEntry(code: 4)]))
        XCTAssertTrue(model.setHook(script, post: true))
        model.inheritAction()
        XCTAssertTrue(model.isInherited(0))
        XCTAssertNil(model.hooks())
    }

    func testImportSummaryShowsFullSourceInsideCombinations() {
        let combo = HostAction.combo(ActionCombo(items: [script, .shortcut(ShortcutTarget(name: "Focus"))]))
        XCTAssertEqual(AppModel.executableSummary(combo), ["Shell:\necho hi", "Shortcut: Focus"])
    }
}
