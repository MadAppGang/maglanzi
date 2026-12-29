import CoreGraphics
import Foundation

/// Control indices for every input source that shares one keymap.
///
/// Vibe Key controls use their wire indices 0–5. Keyboard triggers use a separate range that stays
/// clear of the negative action owners and of the unused device indices 6 and 7.
public enum ControlSlot {
    /// The Vibe Key's three keys, knob press and the two knob turns.
    public static let device = 0..<6
    /// The Vibe Key controls that are physically pressed and released.
    public static let deviceKeys = 0..<4
    /// The knob turns: instantaneous pulses without a release.
    public static let knobTurns = 4..<6
    /// Indices handed out to keyboard triggers.
    public static let keyboardTriggers = 100..<132

    public static func isDevice(_ index: Int) -> Bool { device.contains(index) }
    public static func isKnobTurn(_ index: Int) -> Bool { knobTurns.contains(index) }
    public static func isKeyboardTrigger(_ index: Int) -> Bool { keyboardTriggers.contains(index) }
    /// Any control the gesture router accepts.
    public static func isRoutable(_ index: Int) -> Bool { isDevice(index) || isKeyboardTrigger(index) }
    /// Controls with a press and a release: they support double press, long press, holds and layer switches.
    public static func isPressable(_ index: Int) -> Bool { deviceKeys.contains(index) || isKeyboardTrigger(index) }
}

/// One physical modifier key; the left and right keys are distinct.
public enum ModifierKey: String, Codable, CaseIterable, Sendable, Comparable {
    case leftControl, leftShift, leftOption, leftCommand
    case rightControl, rightShift, rightOption, rightCommand

    /// Display and storage order: Control, Option, Shift, Command, left before right.
    public static let canonicalOrder: [ModifierKey] = [
        .leftControl, .rightControl, .leftOption, .rightOption,
        .leftShift, .rightShift, .leftCommand, .rightCommand
    ]

    public static func < (lhs: ModifierKey, rhs: ModifierKey) -> Bool {
        canonicalOrder.firstIndex(of: lhs)! < canonicalOrder.firstIndex(of: rhs)!
    }

    /// The HID usage of this key, as stored in a `KeyEntry`.
    public var hidCode: UInt8 {
        switch self {
        case .leftControl: return 0xE0
        case .leftShift: return 0xE1
        case .leftOption: return 0xE2
        case .leftCommand: return 0xE3
        case .rightControl: return 0xE4
        case .rightShift: return 0xE5
        case .rightOption: return 0xE6
        case .rightCommand: return 0xE7
        }
    }

    public init?(hidCode: UInt8) {
        guard let key = Self.allCases.first(where: { $0.hidCode == hidCode }) else { return nil }
        self = key
    }

    /// The macOS virtual key code of this key.
    public var virtualKey: CGKeyCode { MacKeyEmitter.virtualKey(for: hidCode)! }

    public init?(virtualKey: CGKeyCode) {
        guard let key = Self.allCases.first(where: { $0.virtualKey == virtualKey }) else { return nil }
        self = key
    }

    /// The device-independent flag shared by both sides, such as `.maskCommand`.
    public var familyFlag: CGEventFlags {
        switch self {
        case .leftControl, .rightControl: return .maskControl
        case .leftShift, .rightShift: return .maskShift
        case .leftOption, .rightOption: return .maskAlternate
        case .leftCommand, .rightCommand: return .maskCommand
        }
    }

    /// The side-specific flag from IOLLEvent.h that tells this key from its twin.
    public var sideFlag: CGEventFlags {
        switch self {
        case .leftControl: return CGEventFlags(rawValue: 0x0001)
        case .leftShift: return CGEventFlags(rawValue: 0x0002)
        case .rightShift: return CGEventFlags(rawValue: 0x0004)
        case .leftCommand: return CGEventFlags(rawValue: 0x0008)
        case .rightCommand: return CGEventFlags(rawValue: 0x0010)
        case .leftOption: return CGEventFlags(rawValue: 0x0020)
        case .rightOption: return CGEventFlags(rawValue: 0x0040)
        case .rightControl: return CGEventFlags(rawValue: 0x2000)
        }
    }

    public var flags: CGEventFlags { familyFlag.union(sideFlag) }

    public var symbol: String {
        switch self {
        case .leftControl, .rightControl: return "⌃"
        case .leftShift, .rightShift: return "⇧"
        case .leftOption, .rightOption: return "⌥"
        case .leftCommand, .rightCommand: return "⌘"
        }
    }

    public var isRight: Bool { [.rightControl, .rightShift, .rightOption, .rightCommand].contains(self) }

    public var title: String {
        let side = isRight ? "Right" : "Left"
        switch self {
        case .leftControl, .rightControl: return "\(side) Control"
        case .leftShift, .rightShift: return "\(side) Shift"
        case .leftOption, .rightOption: return "\(side) Option"
        case .leftCommand, .rightCommand: return "\(side) Command"
        }
    }

    /// The flags of a set of modifier keys, with both the family and the side bits.
    public static func flags(for keys: Set<ModifierKey>) -> CGEventFlags {
        keys.reduce(into: CGEventFlags()) { $0.formUnion($1.flags) }
    }
}

/// A key combination on the Mac keyboard, matched exactly.
///
/// The modifiers must be exactly the ones held, told apart by side; Fn and Caps Lock are ignored.
public enum KeyChord: Hashable, Sendable {
    /// Modifiers plus one key that is not a modifier. `keyCode` is a HID usage, as in `KeyEntry`.
    case combination(modifiers: Set<ModifierKey>, keyCode: UInt8)
    /// A modifier pressed and released on its own.
    case modifier(ModifierKey)

    public var isModifierOnly: Bool {
        if case .modifier = self { return true }
        return false
    }

    /// The modifiers held while the trigger is down.
    public var modifiers: Set<ModifierKey> {
        switch self {
        case .combination(let modifiers, _): return modifiers
        case .modifier(let key): return [key]
        }
    }

    /// The flags the held trigger contributes to the physical modifier state.
    public var heldFlags: CGEventFlags { ModifierKey.flags(for: modifiers) }

    /// The virtual key of the non-modifier key; nil for a lone modifier or an unmappable code.
    public var virtualKey: CGKeyCode? {
        guard case .combination(_, let keyCode) = self else { return nil }
        return MacKeyEmitter.virtualKey(for: keyCode)
    }

    /// Two chords collide when they would match the same keyboard event.
    public func collides(with other: KeyChord) -> Bool {
        switch (self, other) {
        case (.modifier(let lhs), .modifier(let rhs)): return lhs == rhs
        case (.combination(let lhs, _), .combination(let rhs, _)):
            return lhs == rhs && virtualKey != nil && virtualKey == other.virtualKey
        default: return false
        }
    }

    /// Esc on its own cancels dictation, Fn, Caps Lock and modifiers are not keys, and the key needs a macOS mapping.
    public var isValid: Bool {
        switch self {
        case .modifier: return true
        case .combination(let modifiers, let keyCode):
            guard keyCode > 1, keyCode != 0x39, ModifierKey(hidCode: keyCode) == nil,
                  MacKeyEmitter.virtualKey(for: keyCode) != nil else { return false }
            return !(modifiers.isEmpty && keyCode == 0x29)
        }
    }

    /// A short label such as "⌃⌥K" or "Right ⌘".
    public var label: String {
        switch self {
        case .modifier(let key): return (key.isRight ? "Right " : "Left ") + key.symbol
        case .combination(let modifiers, let keyCode):
            let symbols = modifiers.sorted().map(\.symbol)
            var seen = Set<String>()
            let prefix = symbols.filter { seen.insert($0).inserted }.joined()
            return prefix + Self.keyName(keyCode)
        }
    }

    /// The HID usage for a macOS virtual key. Where several usages share one key, the one a Mac keyboard labels wins.
    public static func hidCode(forVirtualKey virtualKey: CGKeyCode) -> UInt8? { reverseKeys[virtualKey] }

    private static let reverseKeys: [CGKeyCode: UInt8] = {
        // F13–F15 share their virtual keys with Print Screen, Scroll Lock and Pause.
        var result: [CGKeyCode: UInt8] = [0x69: 0x68, 0x6B: 0x69, 0x71: 0x6A]
        for code in UInt8(2)...UInt8(0xE7) {
            guard let key = MacKeyEmitter.virtualKey(for: code), result[key] == nil else { continue }
            result[key] = code
        }
        return result
    }()

    private static func keyName(_ code: UInt8) -> String {
        switch code {
        case 0x04...0x1D: return String(UnicodeScalar(UInt8(ascii: "A") + code - 0x04))
        case 0x1E...0x26: return String(code - 0x1D)
        case 0x27: return "0"
        case 0x28: return "↩"
        case 0x29: return "⎋"
        case 0x2A: return "⌫"
        case 0x2B: return "⇥"
        case 0x2C: return "Space"
        case 0x2D: return "-"
        case 0x2E: return "="
        case 0x2F: return "["
        case 0x30: return "]"
        case 0x31, 0x32: return "\\"
        case 0x33: return ";"
        case 0x34: return "'"
        case 0x35: return "`"
        case 0x36: return ","
        case 0x37: return "."
        case 0x38: return "/"
        case 0x3A...0x45: return "F\(code - 0x39)"
        case 0x46: return "Print Screen"
        case 0x47: return "Scroll Lock"
        case 0x48: return "Pause"
        case 0x49: return "Insert"
        case 0x4A: return "↖"
        case 0x4B: return "⇞"
        case 0x4C: return "⌦"
        case 0x4D: return "↘"
        case 0x4E: return "⇟"
        case 0x4F: return "→"
        case 0x50: return "←"
        case 0x51: return "↓"
        case 0x52: return "↑"
        case 0x68...0x6F: return "F\(code - 0x68 + 13)"
        default: return String(format: "Key 0x%02X", code)
        }
    }
}

extension KeyChord: Codable {
    private enum CodingKeys: String, CodingKey { case modifiers, key, modifier }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if let modifier = try values.decodeIfPresent(ModifierKey.self, forKey: .modifier) {
            self = .modifier(modifier)
            return
        }
        let modifiers = try values.decodeIfPresent([ModifierKey].self, forKey: .modifiers) ?? []
        self = .combination(modifiers: Set(modifiers), keyCode: try values.decode(UInt8.self, forKey: .key))
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .modifier(let key): try values.encode(key, forKey: .modifier)
        case .combination(let modifiers, let keyCode):
            if !modifiers.isEmpty { try values.encode(modifiers.sorted(), forKey: .modifiers) }
            try values.encode(keyCode, forKey: .key)
        }
    }
}

/// A Mac keyboard chord that acts as one more control of the keymap.
public struct KeyboardTrigger: Codable, Equatable, Identifiable, Sendable {
    public static let maximumCount = ControlSlot.keyboardTriggers.count
    public static let maximumNameLength = 80

    /// The control index in `ControlSlot.keyboardTriggers`.
    public var index: Int
    public var chord: KeyChord
    public var name: String?
    public var id: Int { index }

    public init(index: Int, chord: KeyChord, name: String? = nil) {
        self.index = index
        self.chord = chord
        self.name = name
    }

    /// The name the user gave, or the chord label.
    public var title: String {
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        return chord.label
    }

    private enum CodingKeys: String, CodingKey { case index, chord, name }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        index = try values.decode(Int.self, forKey: .index)
        chord = try values.decode(KeyChord.self, forKey: .chord)
        name = try values.decodeIfPresent(String.self, forKey: .name)
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(index, forKey: .index)
        try values.encode(chord, forKey: .chord)
        if let name { try values.encode(name, forKey: .name) }
    }
}
