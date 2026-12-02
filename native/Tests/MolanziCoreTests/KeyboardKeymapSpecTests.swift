import XCTest
@testable import MolanziCore

final class KeyboardKeymapSpecTests: XCTestCase {
    private let trigger = KeyboardTrigger(index: 100, chord: .modifier(.rightCommand), name: "Talk")
    private func binding(_ i: Int, _ code: UInt8 = 4) -> ControlActionMap { .init(index: i, press: [KeyEntry(code: code)]) }
    private func object(_ map: HostKeymap) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(map)) as? [String: Any])
    }

    // REQ-12
    func testKeyboardBindingDoesNotChangeLegacyVersionOrDeviceArrays() throws {
        var legacy = HostKeymap.defaultKeymap
        legacy.setControl(binding(0, 5), layer: 1)
        let old = try object(legacy)
        XCTAssertNil(old["keyboardTriggers"])
        XCTAssertNil(old["keyboardControls"])
        let oldLayer = try XCTUnwrap((old["layers"] as? [[String: Any]])?.first)
        XCTAssertNil(oldLayer["keyboardControls"])
        XCTAssertEqual(try HostKeymap.decode(data: JSONSerialization.data(withJSONObject: old)), legacy)

        var extended = legacy
        extended.addKeyboardTrigger(trigger, control: binding(100))
        extended.setControl(binding(100, 6), layer: 1)
        let new = try object(extended)
        XCTAssertEqual(try XCTUnwrap(new["version"] as? Int), try XCTUnwrap(old["version"] as? Int))
        XCTAssertEqual((new["controls"] as? [[String: Any]])?.compactMap { $0["index"] as? Int }, Array(0..<6))
        XCTAssertEqual((new["keyboardControls"] as? [[String: Any]])?.compactMap { $0["index"] as? Int }, [100])
        XCTAssertEqual((new["keyboardTriggers"] as? [[String: Any]])?.count, 1)
        let layer = try XCTUnwrap((new["layers"] as? [[String: Any]])?.first)
        XCTAssertEqual((layer["keyboardControls"] as? [[String: Any]])?.compactMap { $0["index"] as? Int }, [100])
        XCTAssertEqual(try HostKeymap.decode(data: JSONEncoder().encode(extended)), extended)
    }

    // REQ-12
    func testRemovingOverridesRestoresInheritanceAndRemovingTriggerCleansEveryLayer() throws {
        var map = HostKeymap.defaultKeymap
        let device = map.controls
        map.addKeyboardTrigger(trigger, control: binding(100))
        map.setControl(binding(100, 5), layer: 1)
        map.setControl(binding(100, 6), layer: 1)
        map.setControl(binding(100, 7), layer: 2)
        map.setControl(binding(0, 8), layer: 2)
        XCTAssertEqual(map.control(index: 100, layer: 1), binding(100, 6))
        map.removeControl(index: 100, layer: 1)
        XCTAssertFalse(map.layers.contains { $0.id == 1 })
        XCTAssertEqual(map.resolvedControl(index: 100, activeLayers: [1])?.effectivePress, binding(100).effectivePress)
        map.removeControl(index: 0, layer: 0)
        XCTAssertEqual(map.controls, device)
        map.removeKeyboardTrigger(index: 100)
        XCTAssertNil(map.keyboardTrigger(index: 100))
        XCTAssertNil(map.control(index: 100, layer: 0))
        XCTAssertNil(map.control(index: 100, layer: 2))
        XCTAssertEqual(map.control(index: 0, layer: 2), binding(0, 8))
        XCTAssertEqual(map.nextKeyboardTriggerIndex, 100)
        try map.validate()
    }

    // REQ-13
    func testValidationRejectsDuplicateOrOrphanedBindingsAndReservedSlots() throws {
        let devices = HostKeymap.defaultKeymap.controls
        let other = KeyboardTrigger(index: 101, chord: .modifier(.leftCommand))
        let valid = HostKeymap(controls: devices, keyboardTriggers: [trigger, other], keyboardControls: [binding(100), binding(101)])
        try valid.validate()
        for badIndex in [7, 99, 132] {
            var map = valid
            map.keyboardTriggers[0].index = badIndex
            map.keyboardControls[0].index = badIndex
            XCTAssertThrowsError(try map.validate())
        }
        var map = valid
        map.keyboardTriggers[1].chord = trigger.chord
        XCTAssertThrowsError(try map.validate())
        map = valid; map.keyboardTriggers[1].index = 100
        XCTAssertThrowsError(try map.validate())
        map = valid; map.keyboardTriggers[0].chord = .combination(modifiers: [], keyCode: 0x29)
        XCTAssertThrowsError(try map.validate())
        map = valid; map.keyboardControls.removeLast()
        XCTAssertThrowsError(try map.validate())
        map = valid; map.keyboardControls.append(binding(102))
        XCTAssertThrowsError(try map.validate())
        map = valid; map.keyboardControls.append(binding(100))
        XCTAssertThrowsError(try map.validate())
        map = valid; map.layers = [HostLayer(id: 1, keyboardControls: [binding(102)])]
        XCTAssertThrowsError(try map.validate())
    }

    // REQ-13
    func testExactlyThirtyTwoDistinctTriggersFitAndFreedSlotCanBeReused() throws {
        var map = HostKeymap.defaultKeymap
        for i in 0..<32 {
            map.addKeyboardTrigger(.init(index: 100 + i, chord: .combination(modifiers: [], keyCode: UInt8(4 + i))), control: binding(100 + i))
        }
        try map.validate()
        XCTAssertNil(map.nextKeyboardTriggerIndex)
        var overflow = map
        overflow.keyboardTriggers.append(.init(index: 132, chord: .modifier(.leftShift)))
        overflow.keyboardControls.append(binding(132))
        XCTAssertThrowsError(try overflow.validate())
        map.removeKeyboardTrigger(index: 119)
        XCTAssertEqual(map.nextKeyboardTriggerIndex, 119)
    }

    // REQ-13
    func testImportedKeyboardScriptsAndLayerHooksLoseApproval() throws {
        let base = HostAction.script(ScriptAction(source: "base")), hook = HostAction.script(ScriptAction(source: "after"))
        var map = HostKeymap.defaultKeymap
        map.addKeyboardTrigger(trigger, control: .init(index: 100, press: [], pressAction: base))
        map.setControl(.init(index: 100, press: [KeyEntry(code: 5)], pressHooks: GestureHooks(post: hook)), layer: 1)
        XCTAssertTrue(map.executableActions.contains(base))
        XCTAssertTrue(map.executableActions.contains(hook))
        let blocked = map.settingApproval(false)
        XCTAssertNotEqual(blocked.control(index: 100, layer: 0)?.pressAction, base)
        XCTAssertNotEqual(blocked.control(index: 100, layer: 1)?.pressHooks, map.control(index: 100, layer: 1)?.pressHooks)
        XCTAssertEqual(blocked.settingApproval(true), map)
    }
}
