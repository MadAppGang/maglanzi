import CoreGraphics
import Foundation

public enum TriggerRecordingError: LocalizedError, Equatable {
    case capsLock
    case unsupportedKey(UInt16)
    case escapeAlone
    case notAllowed

    public var errorDescription: String? {
        switch self {
        case .capsLock: return "Caps Lock can't be a trigger. Choose another key."
        case .unsupportedKey: return "This key can't be recorded. Choose another key."
        case .escapeAlone: return "Esc on its own cancels dictation. Add a modifier or choose another key."
        case .notAllowed: return "This key can't be a trigger. Choose another key."
        }
    }
}

/// Builds one keyboard trigger from the key events the caller hands it; it never listens to the keyboard itself.
///
/// A key pressed while modifiers are held finishes a combination at once, with the modifiers told apart by side.
/// A modifier pressed and released with nothing else in between finishes as a lone-modifier trigger.
public struct TriggerRecordingSession: Sendable {
    /// The recorded chord, once the recording is complete.
    public private(set) var chord: KeyChord?
    /// The modifiers held right now, for a live preview.
    public private(set) var heldModifiers: Set<ModifierKey> = []
    /// The modifier that is a lone-modifier candidate: pressed first, with nothing else held or pressed since.
    private var lone: ModifierKey?

    public init() {}

    public var isComplete: Bool { chord != nil }

    /// The held modifiers as a label such as "⌃⌥", or an empty string.
    public var preview: String {
        var seen = Set<String>()
        return heldModifiers.sorted().map(\.symbol).filter { seen.insert($0).inserted }.joined()
    }

    public mutating func receiveFlagsChanged(keyCode: UInt16, flags: UInt64) throws {
        guard !isComplete else { return }
        if keyCode == 57 { throw TriggerRecordingError.capsLock }
        let before = heldModifiers
        heldModifiers = Self.modifiers(in: flags)
        // Fn and synthesized flag changes carry no side-specific key; they only refresh the held set.
        guard let key = ModifierKey(virtualKey: CGKeyCode(keyCode)) else {
            if heldModifiers.isEmpty { lone = nil }
            return
        }
        if heldModifiers.contains(key) && !before.contains(key) {
            lone = before.isEmpty ? key : nil
        } else if !heldModifiers.contains(key) {
            if lone == key && heldModifiers.isEmpty { chord = .modifier(key) } else { lone = nil }
        }
    }

    public mutating func receiveKeyDown(keyCode: UInt16, flags: UInt64, isRepeat: Bool = false) throws {
        guard !isComplete, !isRepeat else { return }
        lone = nil
        if keyCode == 57 { throw TriggerRecordingError.capsLock }
        heldModifiers = Self.modifiers(in: flags)
        guard let usage = KeyChord.hidCode(forVirtualKey: CGKeyCode(keyCode)) else {
            throw TriggerRecordingError.unsupportedKey(keyCode)
        }
        let candidate = KeyChord.combination(modifiers: heldModifiers, keyCode: usage)
        guard candidate.isValid else {
            throw heldModifiers.isEmpty && usage == 0x29 ? TriggerRecordingError.escapeAlone : TriggerRecordingError.notAllowed
        }
        chord = candidate
    }

    /// Key releases matter only for lone modifiers, which arrive as flag changes; a released key still clears the candidate.
    public mutating func receiveKeyUp(keyCode: UInt16, flags: UInt64) {
        guard !isComplete else { return }
        lone = nil
        heldModifiers = Self.modifiers(in: flags)
    }

    /// The physical modifiers in a flag set. Without a side bit, a family bit counts as the left key.
    static func modifiers(in flags: UInt64) -> Set<ModifierKey> {
        let value = CGEventFlags(rawValue: flags)
        var result = Set(ModifierKey.allCases.filter { value.contains($0.familyFlag) && value.contains($0.sideFlag) })
        for family in [CGEventFlags.maskControl, .maskShift, .maskAlternate, .maskCommand] where value.contains(family) {
            let twins = ModifierKey.allCases.filter { $0.familyFlag == family }
            if !twins.contains(where: result.contains), let left = twins.first(where: { !$0.isRight }) { result.insert(left) }
        }
        return result
    }
}
