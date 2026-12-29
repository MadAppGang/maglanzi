import Foundation

public enum EmailAddress {
    /// The address in lower case, so that two spellings compare equal; nil when the text is not one address.
    public static func normalized(_ text: String) -> String? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("mailto:") { text.removeFirst(7) }
        return text.range(of: #"^[^\s@,;<>]+@[^\s@,;<>]+$"#, options: .regularExpression) == nil ? nil : text
    }

    /// Every address in a list the user typed, separated by commas, semicolons or spaces.
    public static func list(_ text: String) -> [String] {
        unique(text.components(separatedBy: CharacterSet(charactersIn: ",;").union(.whitespacesAndNewlines)))
    }

    static func unique(_ texts: [String]) -> [String] {
        texts.compactMap(normalized).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    /// A guess at the person's name: "ann.lee@example.com" gives "Ann Lee".
    public static func suggestedName(_ address: String) -> String {
        let local = String(address.prefix { $0 != "@" && $0 != "+" })
        let words = local.split { "._-".contains($0) }.map { $0.prefix(1).uppercased() + $0.dropFirst() }
        return words.isEmpty ? address : words.joined(separator: " ")
    }
}
