import XCTest
@testable import MolanziVoice
@testable import MolanziApp

final class StreamingTextTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 1_000)

    func testNewWordsAreTypedInWithinHalfASecond() {
        let typing = StreamingText.Typing().next("Hello there", start)
        XCTAssertEqual(typing.shown(start), 0)
        XCTAssertGreaterThan(typing.shown(start.addingTimeInterval(0.05)), 0)
        XCTAssertLessThan(typing.shown(start.addingTimeInterval(0.05)), 11)
        XCTAssertEqual(typing.shown(start.addingTimeInterval(0.5)), 11)
        // A long burst is typed faster, still within half a second.
        let long = StreamingText.Typing().next(String(repeating: "a", count: 600), start)
        XCTAssertEqual(long.shown(start.addingTimeInterval(0.5)), 600)
    }

    func testOnlyTheChangedEndIsTypedAgain() {
        let first = StreamingText.Typing().next("Point number two", start)
        let later = start.addingTimeInterval(1)
        let revised = first.next("Point number to the email", later)
        XCTAssertEqual(revised.from, "Point number t".count)
        XCTAssertEqual(revised.shown(later), "Point number t".count)
        // Text that only grows keeps everything typed so far.
        let grown = revised.next("Point number to the email code", later.addingTimeInterval(1))
        XCTAssertEqual(grown.from, "Point number to the email".count)
    }

    func testLanesShowWhenSomethingHappenedAndWhenAStageWaited() {
        typealias Lanes = DictationLanes
        let p = Lanes.pace
        let at = { (tokens: Double) in self.start.addingTimeInterval(tokens * p) }
        var transcribe = DictationProgress.Stage(kind: .transcribe, start: at(2))
        // Before the stage starts its lane is idle; text arrived in the third token; the newest one loads.
        let early = Lanes.tokens([transcribe], signals: [at(2.5)], started: start, now: at(4.4), active: true, slots: 40)
        XCTAssertEqual(early, [.idle, .idle, .worked, .waiting, .loading])
        // A finished stage stops loading; a later idle time shows as idle tokens.
        transcribe.end = at(4)
        let later = Lanes.tokens([transcribe], signals: [at(2.5), at(3.1)], started: start, now: at(6), active: true, slots: 40)
        XCTAssertEqual(later, [.idle, .idle, .worked, .worked, .idle, .idle])
        // A replaced result is faint.
        var dropped = transcribe
        dropped.dropped = true
        XCTAssertEqual(Lanes.tokens([dropped], signals: [at(2.5)], started: start, now: at(4), active: true, slots: 40),
                       [.idle, .idle, .dropped, .dropped])
        // A long dictation is squeezed into the width: its start stays at the left edge.
        let stage = DictationProgress.Stage(kind: .transcribe, start: start, end: start.addingTimeInterval(30))
        let long = Lanes.tokens([stage], signals: [start.addingTimeInterval(1)], started: start, now: start.addingTimeInterval(60),
                                active: true, slots: 40)
        XCTAssertEqual(long.count, 40)
        XCTAssertEqual(long.first, .worked)
        XCTAssertEqual(long.filter { $0 == .waiting }.count, 19)
        XCTAssertEqual(long.last, .idle)
        // When the dictation is over the clock stops at the last stage.
        var progress = DictationProgress(id: UUID(), started: start, live: true, speechModel: "m")
        progress.phase = .finished
        progress.stages = [transcribe]
        XCTAssertEqual(Lanes.end(progress, now: start.addingTimeInterval(30)), transcribe.end)
        // Without activity marks the whole stage counts as worked.
        XCTAssertEqual(Lanes.tokens([transcribe], signals: nil, started: start, now: at(4), active: false, slots: 40),
                       [.idle, .idle, .worked, .worked])
    }

    func testCorrectionInProgressKeepsTheWordsItHasNotReached() {
        let open = WordChange.partial("one two three ten eleven um so yeah", "One, two, three, 10")
        XCTAssertEqual(open.changes, [.same("One,"), .same("two,"), .same("three,"), .removed("ten"), .added("10")])
        XCTAssertEqual(open.pending, ["eleven", "um", "so", "yeah"])
        // A correction far longer than the transcript, or an empty transcript, is compared with all of it.
        XCTAssertEqual(WordChange.partial("hi", (1...30).map(String.init).joined(separator: " ")).pending, [])
        XCTAssertEqual(WordChange.partial("", "a b c d e f g h i j k l").pending, [])
        // Only case and punctuation changed: the word is kept, in its new form.
        XCTAssertEqual(WordChange.between("one two ten", "One, two, 10.", loose: true), [.same("One,"), .same("two,"), .removed("ten"), .added("10.")])
    }

    @MainActor func testFastestModelsComeFirstAndOneOfEachKindIsRecommended() {
        XCTAssertEqual(LocalModels.speech.filter(\.recommended).map(\.id), ["cohere-transcribe-q8"])
        XCTAssertEqual(LocalModels.text.filter(\.recommended).map(\.id), ["gemma-4-e4b"])
        XCTAssertTrue(LocalModels.speech.prefix(2).allSatisfy(\.streaming))
        XCTAssertEqual(LocalModels.text.first?.id, "gemma-4-e2b")
        XCTAssertEqual(LocalModelStore(directory: nil).suggestedTextModel, "gemma-4-e4b")
    }

    func testRecordedWaveformKeepsTheLoudestMomentOfEachStretch() {
        let levels: [Float] = [-60, -10, -50, -50, -30, -70]
        XCTAssertEqual(RecordedWaveform.bars(levels, count: 3), [-10, -50, -30])
        XCTAssertEqual(RecordedWaveform.bars(levels, count: 10), levels)
    }
}
