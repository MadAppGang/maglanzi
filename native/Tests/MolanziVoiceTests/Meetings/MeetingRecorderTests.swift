import XCTest
@testable import MolanziVoice

private final class FakeSource: MeetingAudioSource {
    var onAudio: ((Data) -> Void)?
    var onFailure: ((Error) -> Void)?
    var failure: Error?
    private(set) var running = false

    func start() throws {
        if let failure { throw failure }
        running = true
    }

    func stop() { running = false }

    func play(_ pcm: Data) { onAudio?(pcm) }
}

/// Answers slower for the microphone, so its pieces finish after the others'.
private struct SlowMeTranscriber: MeetingTranscribing {
    func transcribe(_ wav: Data) async throws -> String {
        let peak = try Wave.samples(wav).map(abs).max() ?? 0
        if peak < 0.25 { try await Task.sleep(nanoseconds: 50_000_000) }
        return String(format: "peak %.1f", peak)
    }
}

@MainActor
final class MeetingRecorderTests: XCTestCase {
    private var folder: URL!
    private var microphone: FakeSource!
    private var system: FakeSource!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-recorder-\(UUID().uuidString)")
        microphone = FakeSource()
        system = FakeSource()
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func recorder(_ store: MeetingStore) -> MeetingRecorder {
        MeetingRecorder(store: store, detector: nil, microphone: { [microphone] in microphone! }, systemAudio: { [system] in system! },
                        presence: { _ in MeetingPresence(usesMicrophone: nil, isRunning: true) }, checksPermission: false)
    }

    func testRecordsBothChannelsSeparatelyInSpokenOrder() async throws {
        let store = MeetingStore(url: folder.appendingPathComponent("meetings.json"))
        let recorder = recorder(store)
        try await recorder.start(transcriber: SlowMeTranscriber(), speechModel: "model", app: MeetingApp(id: "us.zoom.xos", name: "zoom.us"),
                                 event: nil, title: nil)
        XCTAssertTrue(recorder.isRecording)
        XCTAssertEqual(store.meetings.first?.title, "Meeting in zoom.us")

        // Me: 5 s of speech, then 5 s of silence. Them: 10 s of speech, then a short rest.
        microphone.play(meetingTone(5, amplitude: 0.2))
        microphone.play(meetingTone(5, amplitude: 0.001))
        system.play(meetingTone(5, amplitude: 0.4))
        system.play(meetingTone(5, amplitude: 0.6))
        system.play(meetingTone(1, amplitude: 0.8))
        let stopped = await recorder.stop()
        let meeting = try XCTUnwrap(stopped)

        XCTAssertFalse(recorder.isRecording)
        XCTAssertFalse(microphone.running || system.running)
        XCTAssertEqual(meeting.segments.map(\.speaker), [.me, .them, .them, .them])
        XCTAssertEqual(meeting.segments.map(\.text), ["peak 0.2", "peak 0.4", "peak 0.6", "peak 0.8"])
        XCTAssertEqual(meeting.segments.map { $0.end - $0.start }, [5, 5, 5, 1])
        XCTAssertNotNil(meeting.end)
        XCTAssertNil(meeting.warning)
        XCTAssertEqual(store.meetings, [meeting])

        // The whole audio of each channel is kept, the silent part included.
        XCTAssertEqual(meeting.audio.map(\.speaker), [.me, .them])
        XCTAssertEqual(try WaveFileWriter.pcm(store.audioURL(meeting.audio[0])).count, 320_000)
        XCTAssertEqual(try WaveFileWriter.pcm(store.audioURL(meeting.audio[1])).count, 352_000)
    }

    func testWithoutTheMacsSoundOnlyTheMicrophoneIsRecorded() async throws {
        let store = MeetingStore(url: folder.appendingPathComponent("meetings.json"))
        system.failure = MeetingError.systemAudioDenied
        let recorder = recorder(store)
        try await recorder.start(transcriber: SlowMeTranscriber(), speechModel: "model", app: nil, event: nil, title: "Standup")
        XCTAssertEqual(recorder.progress.warning, MeetingError.systemAudioDenied.localizedDescription)
        microphone.play(meetingTone(2, amplitude: 0.2))
        let stopped = await recorder.stop()
        let meeting = try XCTUnwrap(stopped)
        XCTAssertEqual(meeting.title, "Standup")
        XCTAssertEqual(meeting.audio.map(\.speaker), [.me])
        XCTAssertEqual(meeting.segments.map(\.text), ["peak 0.2"])
        XCTAssertEqual(meeting.warning, MeetingError.systemAudioDenied.localizedDescription)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: store.audioFolder.path).count, 1)
    }

    func testAMicrophoneFailureStopsTheStart() async throws {
        let store = MeetingStore(url: folder.appendingPathComponent("meetings.json"))
        microphone.failure = MeetingError.microphoneFailed
        let recorder = recorder(store)
        do {
            try await recorder.start(transcriber: SlowMeTranscriber(), speechModel: "model", app: nil, event: nil, title: nil)
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual(error as? MeetingError, .microphoneFailed)
        }
        XCTAssertNil(recorder.meeting)
        XCTAssertEqual(store.meetings, [])
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: store.audioFolder.path))?.count ?? 0, 0)
    }

    func testOneMeetingAtATime() async throws {
        let store = MeetingStore(url: folder.appendingPathComponent("meetings.json"))
        let recorder = recorder(store)
        try await recorder.start(transcriber: SlowMeTranscriber(), speechModel: "model", app: nil, event: nil, title: nil)
        do {
            try await recorder.start(transcriber: SlowMeTranscriber(), speechModel: "model", app: nil, event: nil, title: nil)
            XCTFail("expected a failure")
        } catch {
            XCTAssertEqual(error as? MeetingError, .alreadyRecording)
        }
        await recorder.stop()
    }

    func testFailedPiecesAreCountedAndReported() async throws {
        let store = MeetingStore(url: folder.appendingPathComponent("meetings.json"))
        let recorder = recorder(store)
        try await recorder.start(transcriber: LoudnessTranscriber(failsAbove: 0.5), speechModel: "model", app: nil, event: nil, title: nil)
        microphone.play(meetingTone(5, amplitude: 0.9))
        microphone.play(meetingTone(5, amplitude: 0.2))
        let stopped = await recorder.stop()
        let meeting = try XCTUnwrap(stopped)
        XCTAssertEqual(meeting.segments.map(\.text), ["peak 0.2"])
        XCTAssertEqual(recorder.progress.failures, 1)
        XCTAssertEqual(meeting.warning, "Some parts of the meeting could not be transcribed. too loud")
    }
}
