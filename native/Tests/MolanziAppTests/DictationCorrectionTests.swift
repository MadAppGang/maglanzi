import MolanziCore
import XCTest
@testable import MolanziApp
@testable import MolanziVoice

@MainActor
final class DictationCorrectionTests: XCTestCase {
    private let known: (String) -> Bool = { !["Olanzi", "Lanzi"].contains($0) }

    private func store() -> (DictationHistory, DictationFixes) {
        (DictationHistory(url: nil, defaults: UserDefaults(suiteName: UUID().uuidString)!), DictationFixes(url: nil, isKnownWord: known))
    }

    func testWithoutHistoryThereIsNothingToSave() {
        let (history, fixes) = store()
        let correction = LastDictationCorrection(history: history, fixes: fixes)
        XCTAssertNil(correction.record)
        XCTAssertEqual(correction.text, "")
        XCTAssertEqual(correction.detail, "")
        correction.text = "typed anyway"
        XCTAssertEqual(correction.save(), .unchanged)
        XCTAssertTrue(history.records.isEmpty)
        XCTAssertTrue(fixes.corrections.isEmpty)
    }

    func testFailedDictationsAreSkipped() {
        let (history, fixes) = store()
        history.add(DictationResult(raw: "", text: "", preset: DictationPreset(), failure: "no speech"))
        XCTAssertNil(LastDictationCorrection(history: history, fixes: fixes).record)
        let result = DictationResult(raw: "a", text: "first", preset: DictationPreset())
        history.add(result, date: Date().addingTimeInterval(-60))
        history.add(DictationResult(raw: "", text: "", preset: DictationPreset(), failure: "no speech"))
        XCTAssertEqual(LastDictationCorrection(history: history, fixes: fixes).record?.id, result.id)
    }

    /// The popup and the History tab must leave the transcript and the learned fixes in the same state.
    func testSavingLearnsExactlyAsTheHistoryEditDoes() {
        let text = "please open a Lanzi now", fixed = "please open Olanzi now"
        let (history, fixes) = store()
        let result = DictationResult(raw: "a", text: text, preset: DictationPreset())
        history.add(result)
        history.setPasted(result.id, DictationPaste(processID: 3, applicationName: "Notes", text: text))
        let correction = LastDictationCorrection(history: history, fixes: fixes)
        XCTAssertTrue(correction.detail.hasSuffix(" · Notes"))
        XCTAssertEqual(correction.save(), .unchanged)
        correction.text = fixed + "\n"
        guard case .saved(let saved, let lesson) = correction.save() else { return XCTFail("not saved") }

        let (other, otherFixes) = store()
        other.add(result)
        let expected = other.correct(result.id, text: fixed + "\n", fixes: otherFixes)
        XCTAssertEqual(saved, fixed)
        XCTAssertEqual(lesson, expected)
        XCTAssertEqual(history.records.map(\.text), other.records.map(\.text))
        XCTAssertEqual(history.records.map(\.original), other.records.map(\.original))
        XCTAssertEqual(fixes.corrections, otherFixes.corrections)
        XCTAssertEqual(fixes.terms, otherFixes.terms)
        XCTAssertEqual(fixes.terms, ["Olanzi"])
    }

    func testTheEditorGrowsWithTheTextUpToTenLines() {
        XCTAssertEqual(DictationCorrectionView.height("short"), 40)
        XCTAssertEqual(DictationCorrectionView.height(String(repeating: "line\n", count: 30)), 200)
    }

    func testThePaletteAssignsTheActionToMainActionsOnly() {
        let model = AppModel(demo: true)
        var snapshot = DeviceSnapshot()
        snapshot.demo = true
        snapshot.hostKeymap = .defaultKeymap
        model.receive(snapshot)
        XCTAssertTrue(model.stageAccepts(.editLastDictation))
        XCTAssertTrue(model.assignToStage(.editLastDictation))
        XCTAssertEqual(model.selectedStageAction, .editLastDictation)
        XCTAssertEqual(model.actionLabel(.editLastDictation), "Edit last dictation")
        XCTAssertEqual(model.draft?.version, 6)
    }
}
