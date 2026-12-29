import XCTest
@testable import MolanziCore
@testable import MolanziVoice

@MainActor
final class DictationFixesTests: XCTestCase {
    private let known: (String) -> Bool = { !["Olanzi", "olanzi", "Circl", "Passflow", "passflow", "kubectl", "Lanzi"].contains($0) }
    private func lesson(_ old: String, _ new: String) -> DictationFixes.Lesson { DictationFixes.lesson(from: old, to: new, isKnownWord: known) }

    func testNamesAndMishearingsAreLearned() {
        XCTAssertEqual(lesson("Please open a Lanzi and go.", "Please open Olanzi and go."),
                       .init(corrections: [.init(wrong: "a Lanzi", right: "Olanzi")], terms: ["Olanzi"]))
        XCTAssertEqual(lesson("my vibe key, works", "my Vibe Key, works").terms, ["Vibe Key"])
        XCTAssertEqual(lesson("run cube cuddle now", "run kubectl now").corrections, [.init(wrong: "cube cuddle", right: "kubectl")])
        XCTAssertEqual(lesson("we use there code", "we use their code"), .init(corrections: [.init(wrong: "there", right: "their")]))
        XCTAssertEqual(lesson("tell Circle's team", "tell Circl's team").terms, ["Circl"])
    }

    func testStyleRewritesAndPunctuationAreNotLearned() {
        for (old, new) in [("this is fine", "this is fine."), ("please go", "Please go"), ("we is here", "we are here"),
                           ("same", "same"), ("one two three four five six", "a whole new different longer text"), ("short", "short and more")] {
            XCTAssertTrue(lesson(old, new).isEmpty, old + " / " + new)
        }
    }

    func testFixesReachThePresetAndSurviveRestart() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathComponent("fixes.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let fixes = DictationFixes(url: url, isKnownWord: known)
        _ = fixes.learn(from: "open a Lanzi", to: "open Olanzi")
        _ = fixes.learn(from: "use pass flow", to: "use Passflow")
        XCTAssertEqual(fixes.terms, ["Passflow", "Olanzi"])
        let preset = DictationFixes(url: url, isKnownWord: known).apply(DictationPreset(textProvider: .openAI, textModel: "m", dictionary: ["olanzi"]))
        XCTAssertEqual(preset.dictionary, ["olanzi", "Passflow"])
        let text = UnifiedVoiceBackend.cleanupInstructions(preset)
        XCTAssertTrue(text.contains("\"a Lanzi\" → \"Olanzi\""))
        XCTAssertTrue(fixes.apply(DictationPreset()).corrections.isEmpty)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int, 0o600)
        // The saved preset never contains what was learned.
        XCTAssertEqual(try JSONDecoder().decode(DictationPreset.self, from: JSONEncoder().encode(preset)).corrections, [])
        let full = DictationPreset(dictionary: (0..<100).map(String.init))
        XCTAssertEqual(fixes.apply(full).dictionary.count, 100)
        fixes.remove(term: "Olanzi")
        fixes.remove(.init(wrong: "a Lanzi", right: "Olanzi"))
        XCTAssertEqual(fixes.terms, ["Passflow"])
        XCTAssertEqual(fixes.corrections.map(\.right), ["Passflow"])
        // Undoing a fix replaces it instead of keeping both directions.
        _ = fixes.learn(from: "say Circle now", to: "say Circl now")
        _ = fixes.learn(from: "say Circl now", to: "say Circle now")
        XCTAssertFalse(fixes.corrections.contains { $0.wrong == "Circle" })
    }

    func testEditingKeepsTheFirstText() {
        let history = DictationHistory(url: nil, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let result = DictationResult(raw: "a", text: "one", preset: DictationPreset())
        history.add(result)
        XCTAssertEqual(history.edit(result.id, text: " two "), "one")
        XCTAssertEqual(history.edit(result.id, text: "three"), "two")
        XCTAssertNil(history.edit(result.id, text: "three"))
        XCTAssertNil(history.edit(result.id, text: "  "))
        XCTAssertEqual(history.records.first?.text, "three")
        XCTAssertEqual(history.records.first?.original, "one")
    }

    func testNotesAreSearchableAndAnEmptyNoteRemovesIt() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let history = DictationHistory(url: file, defaults: defaults)
        let result = DictationResult(raw: "a", text: "one", preset: DictationPreset())
        history.add(result)
        history.setNote(result.id, note: "  for the Monday report ")
        XCTAssertEqual(history.records.first?.note, "for the Monday report")
        XCTAssertEqual(history.matching("monday").map(\.id), [result.id])
        let reloaded = DictationHistory(url: file, defaults: defaults)
        reloaded.load()
        XCTAssertEqual(reloaded.records.first?.note, "for the Monday report")
        history.setNote(result.id, note: " ")
        XCTAssertNil(history.records.first?.note)
        XCTAssertTrue(history.matching("monday").isEmpty)
    }

    func testACorrectionSavesTheTranscriptAndLearnsLikeAnEdit() {
        let history = DictationHistory(url: nil, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        let fixes = DictationFixes(url: nil, isKnownWord: known)
        let result = DictationResult(raw: "a", text: "please open a Lanzi now", preset: DictationPreset())
        history.add(result)
        let learned = history.correct(result.id, text: "please open Olanzi now ", fixes: fixes)
        XCTAssertEqual(learned, lesson("please open a Lanzi now", "please open Olanzi now "))
        XCTAssertEqual(history.records.first?.text, "please open Olanzi now")
        XCTAssertEqual(history.records.first?.original, "please open a Lanzi now")
        XCTAssertEqual(fixes.terms, ["Olanzi"])
        XCTAssertNil(history.correct(result.id, text: "please open Olanzi now", fixes: fixes))
        XCTAssertNil(history.correct(UUID(), text: "x", fixes: fixes))
    }

    func testThePlaceOfAPasteIsKeptAndOlderFilesStillLoad() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: file) }
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let history = DictationHistory(url: file, defaults: defaults)
        let failed = DictationResult(raw: "", text: "", preset: DictationPreset(), failure: "no speech")
        let result = DictationResult(raw: "a", text: "one", preset: DictationPreset())
        history.add(result)
        history.add(failed)
        XCTAssertEqual(history.lastFinished?.id, result.id)
        let paste = DictationPaste(processID: 42, bundleIdentifier: "com.example.notes", applicationName: "Notes", elementRole: "AXTextArea", text: "one")
        history.setPasted(result.id, paste)
        let reloaded = DictationHistory(url: file, defaults: defaults)
        reloaded.load()
        XCTAssertEqual(reloaded.records.first { $0.id == result.id }?.pasted, paste)
        // Records written before the paste was kept have no such field.
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [[String: Any]])
        object = object.map { var record = $0; record["pasted"] = nil; return record }
        try JSONSerialization.data(withJSONObject: object).write(to: file)
        let older = DictationHistory(url: file, defaults: defaults)
        older.load()
        XCTAssertNil(older.error)
        XCTAssertEqual(older.records.count, 2)
        XCTAssertNil(older.records.first { $0.id == result.id }?.pasted)
    }
}
