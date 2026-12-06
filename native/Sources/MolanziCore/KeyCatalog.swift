import Foundation

public struct KeyOption: Identifiable, Sendable {
    public let code: UInt8
    public let label: String
    public let category: String
    public var id: UInt8 { code }
}

public enum KeyCatalog {
    public static let categories = ["Common", "Letters", "Numbers", "Function Keys", "Navigation", "Modifiers", "Symbols", "Keypad"]
    /// Key sections in the order the key picker lists them, top to bottom in one scroll area.
    public static let pickerSections = ["Common", "Navigation", "Modifiers", "Letters", "Numbers", "Symbols", "Function Keys", "Keypad"]
    public static let defaults: [UInt8] = [1, 0x28, 0x29, 0x46, 0x4F, 0x2A]
    public static let controlNames = ["Top Key", "Middle Key", "Bottom Key", "Knob Press", "Clockwise Rotation", "Counterclockwise Rotation"]
    public static let options: [KeyOption] = {
        var keys: [KeyOption] = []
        func add(_ code: Int, _ label: String, _ category: String) {
            keys.append(KeyOption(code: UInt8(code), label: label, category: category))
        }
        for i in 0..<26 { add(i + 4, String(UnicodeScalar(65 + i)!), "Letters") }
        for i in 0..<10 { add(i + 0x1E, String((i + 1) % 10), "Numbers") }
        for (i, label) in ["Enter", "Esc", "⌫", "Tab", "Space"].enumerated() { add(i + 0x28, label, "Common") }
        for (i, label) in ["−", "=", "[", "]", "\\", "Non-US #", ";", "'", "`", ",", ".", "/"].enumerated() {
            add(i + 0x2D, label, "Symbols")
        }
        add(0x39, "Caps Lock", "Common")
        for i in 0..<12 { add(i + 0x3A, "F\(i + 1)", "Function Keys") }
        for i in 0..<12 { add(i + 0x68, "F\(i + 13)", "Function Keys") }
        for (i, label) in ["Print Screen", "Scroll Lock", "Pause", "Insert", "Home", "Page Up", "Delete", "End", "Page Down", "→", "←", "↓", "↑"].enumerated() {
            add(i + 0x46, label, "Navigation")
        }
        for (i, label) in ["Num Lock", "KP /", "KP *", "KP −", "KP +", "KP Enter", "KP 1", "KP 2", "KP 3", "KP 4", "KP 5", "KP 6", "KP 7", "KP 8", "KP 9", "KP 0", "KP ."].enumerated() {
            add(i + 0x53, label, "Keypad")
        }
        add(0x65, "Menu", "Common")
        for (i, label) in ["Left Control", "Left Shift", "Left Option", "Left Command", "Right Control", "Right Shift", "Right Option", "Right Command"].enumerated() {
            add(i + 0xE0, label, "Modifiers")
        }
        add(1, "Fn", "Modifiers")
        add(0, "Unassigned", "Common")
        return keys
    }()
    public static func label(_ code: UInt8?) -> String {
        guard let code else { return "Complex Mapping" }
        return options.first(where: { $0.code == code })?.label ?? String(format: "0x%02X", code)
    }
}

public struct KeyProfile: Codable, Identifiable, Equatable {
    public var id: UUID
    public var version: Int
    public var name: String
    public var codes: [UInt8]
    public init(name: String, codes: [UInt8]) {
        self.id = UUID(); self.version = 1; self.name = name; self.codes = codes
    }
    public func validate() throws {
        guard version == 1, codes.count == 6, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.count <= 80, codes.allSatisfy({ code in KeyCatalog.options.contains(where: { $0.code == code }) }) else {
            throw NSError(domain: "Molanzi", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid profile. Import a six-key profile exported by the native Molanzi app."])
        }
    }
}
