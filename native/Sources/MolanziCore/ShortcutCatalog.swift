import Foundation

/// Lists the Apple shortcuts on this Mac.
public enum ShortcutCatalog {
    /// Each line has the form "Name (UUID)"; the name itself may contain parentheses.
    static func parse(_ output: String) -> [ShortcutTarget] {
        output.split(separator: "\n").compactMap { line in
            let text = line.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { return nil }
            if text.hasSuffix(")"), let open = text.range(of: " (", options: .backwards) {
                let identifier = String(text[open.upperBound...].dropLast())
                if UUID(uuidString: identifier) != nil {
                    return ShortcutTarget(identifier: identifier, name: String(text[..<open.lowerBound]))
                }
            }
            return ShortcutTarget(name: text)
        }
    }

    public static func load() async -> [ShortcutTarget] {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                let pipe = Pipe()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
                process.arguments = ["list", "--show-identifiers"]
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = pipe
                process.standardError = FileHandle.nullDevice
                guard (try? process.run()) != nil else { continuation.resume(returning: []); return }
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                continuation.resume(returning: parse(String(decoding: data, as: UTF8.self)))
            }
        }
    }
}
