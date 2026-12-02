import AppKit
import Foundation
import MolanziCore

/// What the user's edits in the history teach: repeated mistakes and new words.
public final class DictationFixes: ObservableObject, @unchecked Sendable {
    public struct Lesson: Equatable, Sendable {
        public var corrections: [DictationCorrection] = []
        public var terms: [String] = []
        public var isEmpty: Bool { corrections.isEmpty && terms.isEmpty }
    }
    private struct Stored: Codable {
        var corrections: [DictationCorrection] = []
        var terms: [String] = []
    }
    public static let limit = 100
    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Molanzi/dictation-fixes.json")
    }

    /// Newest first. Changed on the main thread only.
    @Published public private(set) var corrections: [DictationCorrection] = []
    @Published public private(set) var terms: [String] = []
    @Published public private(set) var error: String?
    private let lock = NSLock()
    private var snapshot = Stored()
    private let url: URL?
    private let isKnownWord: (String) -> Bool

    /// Without an address nothing is stored.
    public init(url: URL?, isKnownWord: ((String) -> Bool)? = nil) {
        self.url = url
        self.isKnownWord = isKnownWord ?? { NSSpellChecker.shared.checkSpelling(of: $0, startingAt: 0).location == NSNotFound }
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            let stored = try JSONDecoder().decode(Stored.self, from: Data(contentsOf: url))
            corrections = stored.corrections
            terms = stored.terms
            snapshot = stored
        } catch {
            let backup = url.deletingPathExtension().appendingPathExtension("unreadable-\(UUID().uuidString).json")
            try? FileManager.default.moveItem(at: url, to: backup)
            self.error = "Learned fixes could not be read. They were kept as " + backup.lastPathComponent + "."
        }
    }

    /// Safe on any thread.
    public func apply(_ preset: DictationPreset) -> DictationPreset {
        lock.lock()
        let stored = snapshot
        lock.unlock()
        var preset = preset
        var seen = Set(preset.dictionary.map { $0.lowercased() })
        let room = max(0, DictationPreset.maximumTerms - preset.dictionary.count)
        preset.dictionary += stored.terms.filter { seen.insert($0.lowercased()).inserted }.prefix(room)
        preset.corrections = preset.textProvider == nil ? [] : stored.corrections
        return preset
    }

    @MainActor
    public func learn(from old: String, to new: String) -> Lesson {
        let lesson = Self.lesson(from: old, to: new, isKnownWord: isKnownWord)
        guard !lesson.isEmpty else { return lesson }
        for item in lesson.corrections {
            // A later fix of the same mistake wins, and reversing one removes it.
            corrections.removeAll { $0.wrong.lowercased() == item.wrong.lowercased() || ($0.wrong == item.right && $0.right == item.wrong) }
            corrections.insert(item, at: 0)
        }
        for term in lesson.terms {
            terms.removeAll { $0.lowercased() == term.lowercased() }
            terms.insert(term, at: 0)
        }
        corrections = Array(corrections.prefix(Self.limit))
        terms = Array(terms.prefix(Self.limit))
        save()
        return lesson
    }

    @MainActor
    public func remove(_ correction: DictationCorrection) { corrections.removeAll { $0 == correction }; save() }
    @MainActor
    public func remove(term: String) { terms.removeAll { $0 == term }; save() }

    private func save() {
        let stored = Stored(corrections: corrections, terms: terms)
        lock.lock()
        snapshot = stored
        lock.unlock()
        guard let url else { return }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(stored).write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            error = nil
        } catch { self.error = "Learned fixes could not be saved: " + error.localizedDescription }
    }

    // MARK: Finding what was fixed

    private static let edges = CharacterSet.punctuationCharacters.union(.symbols)
    private static func bare(_ word: String) -> String {
        var word = word.trimmingCharacters(in: edges)
        for ending in ["'s", "’s"] where word.hasSuffix(ending) { word = String(word.dropLast(2)) }
        return word
    }

    static func lesson(from old: String, to new: String, isKnownWord: (String) -> Bool) -> Lesson {
        let before = old.split(whereSeparator: \.isWhitespace).map(String.init)
        let after = new.split(whereSeparator: \.isWhitespace).map(String.init)
        guard before.count <= 1_500, after.count <= 1_500 else { return Lesson() }
        var removed = Set<Int>(), added = Set<Int>()
        for change in after.difference(from: before) {
            switch change {
            case .remove(let offset, _, _): removed.insert(offset)
            case .insert(let offset, _, _): added.insert(offset)
            }
        }
        var lesson = Lesson()
        var i = 0, j = 0
        while i < before.count || j < after.count {
            let fromBefore = i, fromAfter = j
            while removed.contains(i) || added.contains(j) {
                if removed.contains(i) { i += 1 }
                if added.contains(j) { j += 1 }
            }
            if i == fromBefore && j == fromAfter { i += 1; j += 1; continue }
            // Longer runs are rewrites, not fixes of a word.
            guard (1...4).contains(i - fromBefore), (1...4).contains(j - fromAfter) else { continue }
            let wrong = before[fromBefore..<i].map(bare).filter { !$0.isEmpty }.joined(separator: " ")
            let right = after[fromAfter..<j].map(bare).filter { !$0.isEmpty }.joined(separator: " ")
            guard !wrong.isEmpty, !right.isEmpty, wrong != right, wrong.count <= 100, right.count <= 100 else { continue }
            let terms = terms(after, fromAfter..<j, isKnownWord)
            let similar = wrong.lowercased() != right.lowercased() && right.count >= 4
                && distance(wrong.lowercased(), right.lowercased()) * 2 <= max(wrong.count, right.count)
            // Changes of grammar or style are not mistakes of hearing.
            guard !terms.isEmpty || similar else { continue }
            lesson.corrections.append(DictationCorrection(wrong: wrong, right: right))
            lesson.terms += terms.filter { !lesson.terms.contains($0) }
        }
        return lesson
    }

    /// Names and unusual words, joined when they stand together.
    private static func terms(_ words: [String], _ range: Range<Int>, _ isKnownWord: (String) -> Bool) -> [String] {
        var result: [[String]] = []
        var joins = false
        for index in range {
            let word = bare(words[index])
            let starts = index == 0 || ".?!".contains(words[index - 1].last ?? " ")
            let inner = word.dropFirst()
            let named = word.count >= 2 && !word.hasPrefix("I'") && !word.hasPrefix("I’")
                && (word.first?.isUppercase == true && !starts || inner.contains(where: \.isUppercase)
                    || (word.contains(where: \.isNumber) && word.contains(where: \.isLetter)) || !isKnownWord(word))
            if named, joins { result[result.count - 1].append(word) } else if named { result.append([word]) }
            joins = named
        }
        return result.map { $0.joined(separator: " ") }.filter { $0.count <= DictationPreset.maximumTermLength }
    }

    private static func distance(_ a: String, _ b: String) -> Int {
        let b = Array(b)
        var row = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var previous = row[0]
            row[0] = i + 1
            for (j, y) in b.enumerated() {
                let next = min(row[j] + 1, row[j + 1] + 1, previous + (x == y ? 0 : 1))
                previous = row[j + 1]
                row[j + 1] = next
            }
        }
        return row[b.count]
    }
}
