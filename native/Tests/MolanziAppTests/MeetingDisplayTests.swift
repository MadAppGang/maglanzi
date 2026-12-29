import AVFoundation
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

    func testRecordingCardShowsFreshLiveTextOrTheLastPieces() {
        let now = Date()
        var meeting = Meeting(title: "Call", start: now - 60)
        meeting.segments = [MeetingSegment(start: 0, end: 5, speaker: .me, text: "hello"),
                            MeetingSegment(start: 5, end: 10, speaker: .them, text: "hi [noise] there"),
                            MeetingSegment(start: 10, end: 15, speaker: .them, text: "how are you"),
                            MeetingSegment(start: 15, end: 20, speaker: .me, text: "[music]")]
        // Without live text, consecutive pieces of one side join and annotations go.
        XCTAssertEqual(MeetingPromptView.recentLines(meeting, live: [:], now: now),
                       [.init(speaker: .me, text: "hello"), .init(speaker: .them, text: "hi there how are you")])

        let live: [MeetingSpeaker: MeetingLiveText] = [.them: MeetingLiveText(text: "live words", at: now - 1),
                                                        .me: MeetingLiveText(text: "older words", at: now - 3)]
        XCTAssertEqual(MeetingPromptView.recentLines(meeting, live: live, now: now),
                       [.init(speaker: .me, text: "older words"), .init(speaker: .them, text: "live words")])

        // A live connection that went quiet gives way to the transcribed pieces.
        XCTAssertEqual(MeetingPromptView.recentLines(meeting, live: live, now: now + 30).last?.text, "hi there how are you")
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

    func testOnlyMeetingsWithAnotherSideAndACapableModelAreIdentified() {
        let able = DictationPreset(speechProvider: .elevenLabs, speechModel: "scribe_v3_live")
        let track = MeetingAudioTrack(speaker: .them, fileName: "x-them.wav", offset: 0)
        let them = MeetingSegment(start: 0, end: 1, speaker: .them, text: "hi"), me = MeetingSegment(start: 0, end: 1, speaker: .me, text: "hi")
        let call = Meeting(title: "Call", start: Date(), segments: [them], audio: [track])
        XCTAssertTrue(MeetingCenter.identifies(call, preset: able, enabled: true))
        XCTAssertFalse(MeetingCenter.identifies(call, preset: able, enabled: false))
        XCTAssertFalse(MeetingCenter.identifies(call, preset: DictationPreset(speechProvider: .local, speechModel: "whisper"), enabled: true))
        XCTAssertFalse(MeetingCenter.identifies(Meeting(title: "Call", start: Date(), segments: [me], audio: [track]), preset: able, enabled: true))
        XCTAssertFalse(MeetingCenter.identifies(Meeting(title: "Call", start: Date(), segments: [them]), preset: able, enabled: true))
    }

    func testInvitedPeopleAreNotOfferedTwice() {
        XCTAssertEqual(MeetingCenter.otherPeople([Person(name: "Ann"), Person(name: "Bob")], invited: [.init(name: "ann", emails: [])]).map(\.name), ["Bob"])
    }

    func testTypingFindsPeopleByNameOrAddress() {
        let people: [MeetingStore.Invitee] = [.init(name: "Ann Lee", emails: ["al@home.com"]), .init(name: "Zoë", emails: []), .init(name: "bob@x.com", emails: ["bob@x.com"])]
        func found(_ query: String) -> [String] { MeetingCenter.matching(query, people).map(\.name) }
        XCTAssertEqual(found(""), ["Ann Lee", "Zoë", "bob@x.com"])
        XCTAssertEqual(found("lee an"), ["Ann Lee"])
        XCTAssertEqual(found("HOME"), ["Ann Lee"])
        XCTAssertEqual(found("zoe"), ["Zoë"])
        XCTAssertEqual(found("carl"), [])
    }

    func testFragmentsStartWithTheClickedOneThenTheLongest() {
        let segments = [(0.0, 1.0, 1), (1, 9, 2), (9, 11, 1), (11, 16, 1)].map { MeetingSegment(start: $0.0, end: $0.1, speaker: .them, text: "", voice: $0.2) }
        let meeting = Meeting(title: "", start: Date(), segments: segments)
        XCTAssertEqual(MeetingCenter.fragments(segments[0], in: meeting).map(\.start), [0, 11, 9])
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

    func testLinesHeard() {
        let segments = [MeetingSegment(start: 0, end: 5, speaker: .me, text: "a"), MeetingSegment(start: 3, end: 6, speaker: .them, text: "b"),
                        MeetingSegment(start: 8, end: 9, speaker: .me, text: "c")]
        XCTAssertEqual(MeetingAudioPlayer.lines(at: 1, in: segments, target: .meeting), [0])
        XCTAssertEqual(MeetingAudioPlayer.lines(at: 4, in: segments, target: .meeting), [0, 1])
        XCTAssertEqual(MeetingAudioPlayer.lines(at: 7, in: segments, target: .meeting), [])
        XCTAssertEqual(MeetingAudioPlayer.lines(at: 4, in: segments, target: .fragment(segments[1])), [1])
    }

    /// Plays silence on this Mac's output. Run with MOLANZI_PLAYBACK=1.
    @MainActor func testPlaysFragmentsAndTheMeeting() async throws {
        guard ProcessInfo.processInfo.environment["MOLANZI_PLAYBACK"] == "1" else { throw XCTSkip("Set MOLANZI_PLAYBACK=1") }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = MeetingStore(url: folder.appendingPathComponent("meetings.json"))
        let segments = [MeetingSegment(start: 2, end: 2.6, speaker: .me, text: "a"), MeetingSegment(start: 4, end: 9, speaker: .them, text: "b")]
        let meeting = Meeting(title: "Call", start: Date(), end: Date(), segments: segments, audio: [
            MeetingAudioTrack(speaker: .me, fileName: "me.wav", offset: 0), MeetingAudioTrack(speaker: .them, fileName: "them.wav", offset: 0.5)])
        for track in meeting.audio {
            let url = store.audioURL(track)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 160_000))
            buffer.frameLength = 160_000
            try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        }
        let player = MeetingAudioPlayer()
        // The first sound of a process waits for the audio device.
        let clicked = Date()
        player.play(segments[0], of: meeting, store: store)
        XCTAssertLessThan(Date().timeIntervalSince(clicked), 0.05, "a click never waits for the recording")
        while !player.playing, Date().timeIntervalSince(clicked) < 10 { try await Task.sleep(for: .milliseconds(10)) }
        print("PLAYBACK first sound after", Date().timeIntervalSince(clicked))
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertTrue(player.plays(segments[0], of: meeting.id))
        XCTAssertEqual(player.lines, [0])
        try await Task.sleep(for: .milliseconds(800))
        XCTAssertFalse(player.playing, "a fragment ends by itself")

        // Of several quick clicks only the last one plays.
        for segment in [segments[0], segments[1], segments[0], segments[1]] { player.play(segment, of: meeting, store: store) }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertTrue(player.plays(segments[1], of: meeting.id))
        XCTAssertEqual(player.clock.position, 4.4, accuracy: 0.35)
        player.toggle(meeting, store: store)
        XCTAssertFalse(player.playing)
        player.play(meeting, store: store, at: 8)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(player.playing)
        XCTAssertFalse(player.playsFragment)
        XCTAssertEqual(player.duration, 10.5, accuracy: 0.1)
        player.close()
        XCTAssertFalse(player.playing)
        XCTAssertFalse(player.isCurrent(meeting.id))
    }
}
