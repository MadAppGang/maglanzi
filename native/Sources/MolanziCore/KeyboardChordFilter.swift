import CoreGraphics
import Foundation

/// What a keyboard trigger did, by control index only; key content never leaves the filter.
enum KeyboardTriggerSignal: Equatable, Sendable {
    case press(Int)
    case release(Int)
    /// Another key, a click or a scroll joined a lone modifier, so it was part of a shortcut.
    case abort(Int)
}

/// Decides, for each keyboard event, whether a trigger fired and whether the event is consumed.
///
/// Pure: it never reads the system state, so the event tap and the tests drive it the same way.
/// - A combination is consumed on its key down, together with that key's autorepeats and its key up.
/// - Modifier events always pass through, so a lone modifier can never be blocked.
/// - A lone modifier is a candidate only when nothing else is held; any other key, modifier,
///   click or scroll aborts it. The release still follows, so the router can drop the gesture cleanly.
struct KeyboardChordFilter {
    enum Input: Equatable {
        case keyDown(keyCode: CGKeyCode, autorepeat: Bool)
        case keyUp(keyCode: CGKeyCode)
        /// A modifier, Caps Lock or Fn changed; `flags` are the event's flags after the change.
        case flagsChanged(keyCode: CGKeyCode, flags: CGEventFlags)
        /// A mouse button or scroll wheel.
        case pointer
    }

    struct Output: Equatable {
        var consume = false
        var signals: [KeyboardTriggerSignal] = []
    }

    private struct ComboKey: Hashable {
        let modifiers: Set<ModifierKey>
        let virtualKey: CGKeyCode
    }

    private var combinations: [ComboKey: Int] = [:]
    private var loneModifiers: [ModifierKey: Int] = [:]
    /// Real modifier keys down, by side.
    private var modifiers = Set<ModifierKey>()
    /// Non-modifier keys down that passed through.
    private var keys = Set<CGKeyCode>()
    /// Consumed keys and the trigger each one fired.
    private var consumed: [CGKeyCode: Int] = [:]
    /// The lone-modifier trigger that is down, and whether another key already joined it.
    private var lone: (key: ModifierKey, index: Int, aborted: Bool)?

    init(triggers: [KeyboardTrigger] = []) { update(triggers: triggers) }

    /// True when a trigger is down and owes a release.
    var isHolding: Bool { lone != nil || !consumed.isEmpty }

    /// Replaces the watched triggers. Triggers that were down are released, so no gesture is left half done;
    /// their keys then pass through untouched.
    @discardableResult
    mutating func update(triggers: [KeyboardTrigger]) -> [KeyboardTriggerSignal] {
        var combinations: [ComboKey: Int] = [:]
        var loneModifiers: [ModifierKey: Int] = [:]
        for trigger in triggers {
            switch trigger.chord {
            case .modifier(let key): loneModifiers[key] = trigger.index
            case .combination(let modifiers, _):
                guard let virtualKey = trigger.chord.virtualKey else { continue }
                combinations[ComboKey(modifiers: modifiers, virtualKey: virtualKey)] = trigger.index
            }
        }
        guard combinations != self.combinations || loneModifiers != self.loneModifiers else { return [] }
        self.combinations = combinations
        self.loneModifiers = loneModifiers
        return releaseAll()
    }

    /// The tap was interrupted, so the key state is unknown: release every trigger and start over.
    mutating func reset() -> [KeyboardTriggerSignal] {
        let signals = releaseAll()
        modifiers.removeAll()
        keys.removeAll()
        return signals
    }

    mutating func handle(_ input: Input) -> Output {
        var output = Output()
        switch input {
        case .pointer:
            abortLone(&output)
        case .flagsChanged(let keyCode, let flags):
            // Fn and Caps Lock are not part of any chord.
            guard let key = ModifierKey(virtualKey: keyCode) else { return output }
            if flags.contains(key.sideFlag) {
                abortLone(&output)
                let alone = modifiers.isEmpty && keys.isEmpty
                modifiers.insert(key)
                if alone, let index = loneModifiers[key] {
                    lone = (key, index, false)
                    output.signals.append(.press(index))
                }
            } else {
                modifiers.remove(key)
                if let current = lone, current.key == key {
                    lone = nil
                    output.signals.append(.release(current.index))
                }
            }
        case .keyDown(let keyCode, let autorepeat):
            if consumed[keyCode] != nil {
                output.consume = true
                return output
            }
            abortLone(&output)
            if !autorepeat, let index = combinations[ComboKey(modifiers: modifiers, virtualKey: keyCode)] {
                consumed[keyCode] = index
                output.consume = true
                output.signals.append(.press(index))
            } else {
                keys.insert(keyCode)
            }
        case .keyUp(let keyCode):
            if let index = consumed.removeValue(forKey: keyCode) {
                output.consume = true
                output.signals.append(.release(index))
            } else {
                keys.remove(keyCode)
            }
        }
        return output
    }

    private mutating func abortLone(_ output: inout Output) {
        guard let current = lone, !current.aborted else { return }
        lone = (current.key, current.index, true)
        output.signals.append(.abort(current.index))
    }

    private mutating func releaseAll() -> [KeyboardTriggerSignal] {
        var signals: [KeyboardTriggerSignal] = []
        if let current = lone { signals.append(.release(current.index)) }
        lone = nil
        signals += consumed.values.sorted().map(KeyboardTriggerSignal.release)
        consumed.removeAll()
        return signals
    }
}
