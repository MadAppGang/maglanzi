import XCTest
import MolanziCore
import MolanziVoice
@testable import MolanziApp

@MainActor
final class MeetingDisplayTests: XCTestCase {
    func testClockShowsMinutesAndHours() {
        XCTAssertEqual(MeetingCenter.clock(0), "0:00")
        XCTAssertEqual(MeetingCenter.clock(65.9), "1:05")
        XCTAssertEqual(MeetingCenter.clock(3729), "1:02:09")
        XCTAssertEqual(MeetingCenter.clock(-3), "0:00")
    }

    func testWorkLabelsSayWhatIsHappening() {
        XCTAssertEqual(MeetingCenter.label(MeetingWork(kind: .transcribing, done: 120, total: 640)), "Transcribing · 120 of 640")
        XCTAssertEqual(MeetingCenter.label(MeetingWork(kind: .transcribing, done: 0, total: 0)), "Transcribing…")
        XCTAssertEqual(MeetingCenter.label(MeetingWork(kind: .identifyingSpeakers, done: 0, total: 0)), "Identifying speakers…")
        XCTAssertEqual(MeetingCenter.label(MeetingWork(kind: .summarizing, done: 0, total: 0)), "Summarizing…")
        XCTAssertEqual(MeetingCenter.label(MeetingWork(kind: .compressing, done: 0, total: 0)), "Compressing audio…")
        XCTAssertNil(MeetingCenter.fraction(MeetingWork(kind: .summarizing, done: 0, total: 0)))
        XCTAssertEqual(MeetingCenter.fraction(MeetingWork(kind: .transcribing, done: 1, total: 4)), 0.25)
    }

    func testSummaryChoicesNeedATextModelAndSkipDuplicates() {
        let speechOnly = DictationPreset(speechProvider: .local, speechModel: "whisper", textProvider: nil)
        let cleanup = DictationPreset(speechProvider: .openAI, speechModel: "gpt-transcribe", textProvider: .anthropic, textModel: "claude")
        var same = cleanup
        same.speechModel = "other"
        let library = [NamedHostAction(name: "Plain", slot: 0, action: .dictation(speechOnly)),
                       NamedHostAction(name: "Clean", slot: 1, action: .dictation(cleanup)),
                       NamedHostAction(name: "Again", slot: 2, action: .dictation(same))]
        let choices = MeetingCenter.summaryChoices(library)
        XCTAssertEqual(choices.map(\.name), ["Clean · claude"])
        XCTAssertEqual(choices.first?.preset, cleanup)
    }

    func testCalendarCheckboxesToggleAndAllMeansEveryCalendar() {
        let all: Set<String> = ["a", "b", "c"]
        let off = MeetingCenter.choosing("a", on: false, chosen: nil, all: all)
        XCTAssertEqual(off, ["b", "c"])
        let again = MeetingCenter.choosing("a", on: true, chosen: off, all: all)
        XCTAssertNil(again, "Choosing every calendar includes ones added later")
        XCTAssertEqual(MeetingCenter.choosing("b", on: false, chosen: ["b"], all: all), [])
    }

    func testAppRowsHideSuggestedAppsThatAreNotInstalled() {
        let zoom = MeetingApp(id: "us.zoom.xos", name: "Zoom")
        let teams = MeetingApp(id: "com.microsoft.teams2", name: "Teams")
        let slack = MeetingApp(id: "com.tinyspeck.slackmacgap", name: "Slack")
        let rows = MeetingCenter.appRows(listened: [slack, teams], suggested: [zoom, teams]) { $0.id != "us.zoom.xos" }
        XCTAssertEqual(rows.map(\.name), ["Slack", "Teams"])
        let installed = MeetingCenter.appRows(listened: [], suggested: [zoom]) { _ in true }
        XCTAssertEqual(installed.map(\.name), ["Zoom"])
    }

    func testSpeakerTonesAreStable() {
        XCTAssertNil(MeetingCenter.toneIndex("me"))
        XCTAssertEqual(MeetingCenter.toneIndex("them"), 0)
        XCTAssertEqual(MeetingCenter.toneIndex("them-2"), 1)
        XCTAssertEqual(MeetingCenter.toneIndex("them-3"), 2)
        XCTAssertEqual(MeetingCenter.toneIndex("guest"), MeetingCenter.toneIndex("guest"))
    }

    func testLanePlacesTrackByItsOffset() {
        var track = MeetingAudioTrack(speaker: .them, fileName: "x.m4a", offset: 5)
        track.duration = 5
        track.peaks = [255, 0, 0, 0, 0]
        let lane = MeetingCenter.lane(track, bins: 10, total: 10)
        XCTAssertEqual(lane.count, 10)
        XCTAssertEqual(Array(lane.prefix(5)), [0, 0, 0, 0, 0], "No audio before the track starts")
        XCTAssertEqual(lane[5], 1)
        XCTAssertEqual(lane[9], 0)
        XCTAssertEqual(MeetingCenter.lane(MeetingAudioTrack(speaker: .me, fileName: "y", offset: 0), bins: 3, total: 10), [0, 0, 0])
    }

    func testCopiedTextHasSummaryNamesAndNote() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("molanzi-tests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "meeting-display-\(UUID().uuidString)"))
        let store = MeetingStore(url: folder.appendingPathComponent("meetings.json"))
        let center = MeetingCenter(store: store, defaults: defaults)
        var meeting = Meeting(title: "Planning", start: Date(timeIntervalSince1970: 0), end: Date(timeIntervalSince1970: 600),
                              segments: [MeetingSegment(start: 2, end: 4, speaker: .me, text: "Hello"),
                                         MeetingSegment(start: 65, end: 70, speaker: .them, text: "Hi there")],
                              note: "Follow up")
        meeting.summary = MeetingSummary(title: "Plan", overview: "We planned.", topics: ["Roadmap"], outcomes: ["Ship it"],
                                         actionItems: ["Write the post"], model: "claude", created: Date())
        let text = center.text(meeting)
        XCTAssertTrue(text.contains("We planned."))
        XCTAssertTrue(text.contains("Topics:\n- Roadmap"))
        XCTAssertTrue(text.contains("Results:\n- Ship it"))
        XCTAssertTrue(text.contains("Action items:\n- Write the post"))
        XCTAssertTrue(text.contains("[0:02] " + store.displayName(meeting.segments[0], in: meeting) + ": Hello"))
        XCTAssertTrue(text.contains("[1:05] " + store.displayName(meeting.segments[1], in: meeting) + ": Hi there"))
        XCTAssertTrue(text.hasSuffix("Note: Follow up"))
    }

    func testSummaryPresetIsRemembered() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "meeting-summary-\(UUID().uuidString)"))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("molanzi-tests-\(UUID().uuidString)/meetings.json")
        let preset = DictationPreset(speechProvider: .openAI, speechModel: "gpt-transcribe", textProvider: .anthropic, textModel: "claude")
        MeetingCenter(store: MeetingStore(url: url), defaults: defaults).summaryPreset = preset
        XCTAssertEqual(MeetingCenter(store: MeetingStore(url: url), defaults: defaults).summaryPreset, preset)
        let center = MeetingCenter(store: MeetingStore(url: url), defaults: defaults)
        center.summaryPreset = nil
        XCTAssertNil(defaults.data(forKey: MeetingCenter.summaryPresetKey))
    }
}
