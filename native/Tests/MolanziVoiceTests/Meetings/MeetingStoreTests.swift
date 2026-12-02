import XCTest
@testable import MolanziVoice

/// Answers with the speaker's loudness, so a test can tell which piece became which text.
struct LoudnessTranscriber: MeetingTranscribing {
    var failsAbove: Float = 2

    func transcribe(_ wav: Data) async throws -> String {
        let samples = try Wave.samples(wav)
        let peak = samples.map(abs).max() ?? 0
        if peak > failsAbove { throw VoiceError.provider("too loud") }
        return String(format: "peak %.1f", peak)
    }
}

@MainActor
final class MeetingStoreTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("meetings-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private var url: URL { folder.appendingPathComponent("meetings.json") }

    private func meeting(_ title: String, start: TimeInterval) -> Meeting {
        Meeting(title: title, start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: start + 60),
                app: MeetingApp(id: "us.zoom.xos", name: "zoom.us"),
                event: CalendarEvent(id: "e", title: title, start: Date(timeIntervalSince1970: start), end: Date(timeIntervalSince1970: start + 3_600),
                                     attendees: ["Ann", "bob@example.com"], joinURL: URL(string: "https://meet.google.com/abc-defg-hij"),
                                     calendarID: "c", calendarName: "Work", accountName: "me@example.com"),
                segments: [MeetingSegment(start: 0, end: 5, speaker: .me, text: "Hello"), MeetingSegment(start: 5, end: 10, speaker: .them, text: "Hi")],
                note: "Follow up", audio: [MeetingAudioTrack(speaker: .me, fileName: "a-me.wav", offset: 0.1)], speechModel: "whisper")
    }

    func testRoundTripNewestFirst() throws {
        let store = MeetingStore(url: url)
        let old = meeting("Old", start: 1_000)
        let new = meeting("New", start: 2_000)
        store.save(old)
        store.save(new)
        XCTAssertEqual(store.meetings.map(\.title), ["New", "Old"])

        let reloaded = MeetingStore(url: url)
        reloaded.load()
        XCTAssertEqual(reloaded.meetings, [new, old])
        let permissions = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(permissions, 0o600)
        XCTAssertEqual(store.audioFolder, folder.appendingPathComponent("meeting-audio"))
    }

    func testSavingAgainReplacesTheMeeting() {
        let store = MeetingStore(url: url)
        var first = meeting("Draft", start: 1_000)
        store.save(first)
        first.end = nil
        first.segments = []
        store.save(first)
        XCTAssertEqual(store.meetings, [first])
    }

    func testRenameNoteAndRemove() throws {
        let store = MeetingStore(url: url)
        let saved = meeting("Sync", start: 1_000)
        store.save(saved)
        try FileManager.default.createDirectory(at: store.audioFolder, withIntermediateDirectories: true)
        let audio = store.audioURL(saved.audio[0])
        FileManager.default.createFile(atPath: audio.path, contents: Data([1, 2]))

        store.rename(saved.id, title: "  Weekly sync ")
        store.setNote(saved.id, note: " ")
        XCTAssertEqual(store.meeting(saved.id)?.title, "Weekly sync")
        XCTAssertNil(store.meeting(saved.id)?.note)

        store.remove(saved.id)
        XCTAssertEqual(store.meetings, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        let reloaded = MeetingStore(url: url)
        reloaded.load()
        XCTAssertEqual(reloaded.meetings, [])
    }

    func testAnUnreadableFileIsKeptAside() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        let store = MeetingStore(url: url)
        store.load()
        XCTAssertNotNil(store.error)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.contains("unreadable") }.count, 1)
    }

    func testTranscribesTheKeptRecordingAgain() async throws {
        let store = MeetingStore(url: url)
        let me = MeetingAudioTrack(speaker: .me, fileName: "x-me.wav", offset: 0)
        let them = MeetingAudioTrack(speaker: .them, fileName: "x-them.wav", offset: 2)
        for (track, pcm) in [(me, meetingTone(5, amplitude: 0.3) + meetingTone(5, amplitude: 0)),
                             (them, meetingTone(5, amplitude: 0.6) + meetingTone(3, amplitude: 0.5))] {
            let writer = try WaveFileWriter(url: store.audioURL(track))
            try writer.append(pcm)
            try writer.close()
        }
        var saved = meeting("Sync", start: 1_000)
        saved.audio = [me, them]
        store.save(saved)

        try await store.transcribeAgain(saved.id, speechModel: "other", transcriber: LoudnessTranscriber())
        let result = try XCTUnwrap(store.meeting(saved.id))
        // Each channel is shorter than the longest piece, so it is transcribed whole.
        XCTAssertEqual(result.segments.map(\.text), ["peak 0.3", "peak 0.6"])
        XCTAssertEqual(result.segments.map(\.start), [0, 2])
        XCTAssertEqual(result.segments.map(\.speaker), [.me, .them])
        XCTAssertEqual(result.speechModel, "other")
        XCTAssertNil(result.warning)
    }

    func testAFailedTranscriptionKeepsTheEarlierText() async throws {
        let store = MeetingStore(url: url)
        let track = MeetingAudioTrack(speaker: .me, fileName: "y-me.wav", offset: 0)
        let writer = try WaveFileWriter(url: store.audioURL(track))
        try writer.append(meetingTone(5, amplitude: 0.9))
        try writer.close()
        var saved = meeting("Sync", start: 1_000)
        saved.audio = [track]
        store.save(saved)

        do {
            try await store.transcribeAgain(saved.id, speechModel: "other", transcriber: LoudnessTranscriber(failsAbove: 0.5))
            XCTFail("expected a failure")
        } catch MeetingError.transcriptionFailed {}
        XCTAssertEqual(store.meeting(saved.id)?.segments, saved.segments)
    }

    func testWithoutRecordingsThereIsNothingToTranscribe() async {
        let store = MeetingStore(url: url)
        let saved = meeting("Sync", start: 1_000)
        store.save(saved)
        do {
            try await store.transcribeAgain(saved.id, speechModel: "other", transcriber: LoudnessTranscriber())
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual(error as? MeetingError, .recordingMissing)
        }
    }
}
