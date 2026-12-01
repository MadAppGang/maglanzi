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

    func testLanesAddATokenEveryHalfSecondAndLoadTheNewest() {
        typealias Lanes = DictationLanes
        let p = Lanes.pace
        var transcribe = DictationProgress.Stage(kind: .transcribe, start: start.addingTimeInterval(2 * p))
        // Before the stage starts its lane is idle; while it runs the newest token loads.
        let early = Lanes.tokens([transcribe], started: start, now: start.addingTimeInterval(4.4 * p), active: true)
        XCTAssertEqual(early, [.idle, .idle, .worked, .worked, .loading])
        // A finished stage stops loading; a later idle time shows as idle tokens.
        transcribe.end = start.addingTimeInterval(4 * p)
        let later = Lanes.tokens([transcribe], started: start, now: start.addingTimeInterval(6 * p), active: true)
        XCTAssertEqual(later, [.idle, .idle, .worked, .worked, .idle, .idle])
        // A replaced result is faint.
        var dropped = transcribe
        dropped.dropped = true
        XCTAssertEqual(Lanes.tokens([dropped], started: start, now: start.addingTimeInterval(4 * p), active: true), [.idle, .idle, .dropped, .dropped])
        // A long dictation keeps only the newest tokens.
        let long = Lanes.tokens([transcribe], started: start, now: start.addingTimeInterval(60), active: true)
        XCTAssertEqual(long.count, Lanes.slots)
        XCTAssertEqual(Set(long), [.idle])
        // When the dictation is over the clock stops at the last stage.
        var progress = DictationProgress(id: UUID(), started: start, live: true, speechModel: "m")
        progress.phase = .finished
        progress.stages = [transcribe]
        XCTAssertEqual(Lanes.end(progress, now: start.addingTimeInterval(30)), transcribe.end)
    }

    @MainActor func testFastestModelsComeFirstAndOneOfEachKindIsRecommended() {
        XCTAssertEqual(LocalModels.speech.filter(\.recommended).map(\.id), ["cohere-transcribe-q8"])
        XCTAssertEqual(LocalModels.text.filter(\.recommended).map(\.id), ["gemma-4-e4b"])
        XCTAssertTrue(LocalModels.speech.prefix(2).allSatisfy(\.streaming))
        XCTAssertEqual(LocalModels.text.first?.id, "gemma-4-e2b")
        XCTAssertEqual(LocalModelStore(directory: nil).suggestedTextModel, "gemma-4-e4b")
    }
}
