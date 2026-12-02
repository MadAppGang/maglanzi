import Foundation

/// Modifiers toggled in the key picker, waiting for a regular key to complete them into one shortcut.
/// Entries always come out in one canonical order, Control, Option, Shift, Command (left before right), then Fn,
/// then the key, which is the order shortcut recording produces, so a recorded shortcut compares equal.
public struct KeyCombination: Equatable, Sendable {
    /// HID usages of the side-specific modifiers in canonical order, followed by Fn (usage 1).
    public static let modifierOrder: [UInt8] = [0xE0, 0xE4, 0xE2, 0xE6, 0xE1, 0xE5, 0xE3, 0xE7, 1]

    public private(set) var modifiers: Set<UInt8>

    /// Codes that are not modifiers are ignored.
    public init(modifiers: Set<UInt8> = []) {
        self.modifiers = modifiers.filter(Self.isModifier)
    }

    /// Takes the modifiers of an assignment made of distinct modifiers plus exactly one regular key.
    /// Any other assignment, including modifiers on their own, gives an empty combination.
    public init(seeding action: HostAction?) {
        self.init()
        guard case .keyboard(let entries)? = action, entries.allSatisfy({ $0.type == 2 }) else { return }
        let codes = entries.map(\.code)
        let modifierCodes = codes.filter(Self.isModifier)
        guard codes.count - modifierCodes.count == 1, Set(modifierCodes).count == modifierCodes.count else { return }
        modifiers = Set(modifierCodes)
    }

    public static func isModifier(_ code: UInt8) -> Bool { modifierOrder.contains(code) }

    public var isEmpty: Bool { modifiers.isEmpty }

    public func contains(_ code: UInt8) -> Bool { modifiers.contains(code) }

    /// Turns a modifier on or off. Other codes leave the combination unchanged.
    public mutating func toggle(_ code: UInt8) {
        guard Self.isModifier(code) else { return }
        if modifiers.contains(code) { modifiers.remove(code) } else { modifiers.insert(code) }
    }

    public mutating func clear() { modifiers.removeAll() }

    /// The toggled modifiers alone, in canonical order.
    public var modifierEntries: [KeyEntry] {
        Self.modifierOrder.filter(modifiers.contains).map { KeyEntry(code: $0) }
    }

    /// The toggled modifiers followed by `code`. A modifier code is merged into the modifiers instead.
    public func entries(completing code: UInt8) -> [KeyEntry] {
        if Self.isModifier(code) {
            return KeyCombination(modifiers: modifiers.union([code])).modifierEntries
        }
        return modifierEntries + [KeyEntry(code: code)]
    }
}
