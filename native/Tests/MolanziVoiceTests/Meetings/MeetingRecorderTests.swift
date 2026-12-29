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

/// Takes a while per piece and records how many pieces ran at once.
private final class ParallelTranscriber: MeetingTranscribing, @unchecked Sendable {
    private let lock = NSLock()
    private var running = 0
    private(set) var most = 0
    var maximumConcurrency: Int { 4 }

    func transcribe(_ wav: Data) async throws -> String {
        lock.withLock { running += 1; most = max(most, running) }
        try await Task.sleep(nanoseconds: 100_000_000)
        lock.withLock { running -= 1 }
        return "piece"
    }
}

private final class Received: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    var pcm: Data { lock.withLock { data } }
    func add(_ pcm: Data) { lock.withLock { data.append(pcm) } }
}

/// Repeats what it is sent as the words heard so far.
private final class EchoLive: LiveTranscribing, @unchecked Sendable {
    var onUpdate: (@Sendable (LiveUpdate) -> Void)?
    private(set) var cancelled = false
    private var count = 0
    func start() {}
    func send(_ pcm: Data) {
        count += 1
        onUpdate?(.heard(text: "words \(count)", interim: "and more"))
    }
    func finish() async throws -> String { "" }
    func cancel() { cancelled = true }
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

    /// Keeps the WAV files, which the tests read back.
    private func makeStore() -> MeetingStore {
        let store = MeetingStore(url: folder.appendingPathComponent("meetings.json"))
        store.compactsAudio = false
        return store
    }

    private func recorder(_ store: MeetingStore) -> MeetingRecorder {
        MeetingRecorder(store: store, detector: nil, microphone: { [microphone] in microphone! }, systemAudio: { [system] in system! },
                        presence: { _ in MeetingPresence(usesMicrophone: nil, isRunning: true) }, checksPermission: false)
    }

    func testRecordsBothChannelsSeparatelyInSpokenOrder() async throws {
        let store = makeStore()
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
        let store = makeStore()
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

    func testAMicrophoneThatSendsOnlyZerosIsReportedUntilItSounds() async throws {
        let store = makeStore()
        let recorder = recorder(store)
        try await recorder.start(transcriber: SlowMeTranscriber(), speechModel: "model", app: nil, event: nil, title: nil)
        func waitForTick() async throws { try await Task.sleep(nanoseconds: UInt64((MeetingRecorder.tick + 0.3) * 1_000_000_000)) }
        microphone.play(Data(count: 32_000 * 4))
        try await waitForTick()
        XCTAssertNil(recorder.progress.warning, "too early to tell")
        microphone.play(Data(count: 32_000 * 2))
        try await waitForTick()
        XCTAssertEqual(recorder.progress.warning, MeetingRecorder.deadMicrophone)
        microphone.play(meetingTone(1, amplitude: 0.001))
        try await waitForTick()
        XCTAssertNil(recorder.progress.warning)
        microphone.play(meetingTone(1, amplitude: 0.2))
        let stopped = await recorder.stop()
        XCTAssertNil(stopped?.warning)
    }

    /// Records the default microphone for real: MOLANZI_MICROPHONE=1. Only the loudness is looked at.
    func testTheDefaultMicrophoneSendsSound() async throws {
        guard ProcessInfo.processInfo.environment["MOLANZI_MICROPHONE"] != nil else { throw XCTSkip("Set MOLANZI_MICROPHONE to run it.") }
        let microphone = MeetingMicrophone()
        let received = Received()
        microphone.onAudio = { received.add($0) }
        try microphone.start()
        try await Task.sleep(nanoseconds: 3_000_000_000)
        microphone.stop()
        let pcm = received.pcm
        print("RESULT", AudioInputDevices.systemDefault()?.name ?? "none", MeetingAudioFormat.seconds(pcm), "s, peak", MicrophoneStreamer.decibels(pcm), "dB")
        XCTAssertEqual(MeetingAudioFormat.seconds(pcm), 3, accuracy: 0.5)
        XCTAssertGreaterThan(MeetingAudioFormat.rms(pcm), 0)
    }

    func testAMicrophoneFailureStopsTheStart() async throws {
        let store = makeStore()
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

    func testPiecesOfACallAreTranscribedAtTheSameTime() async throws {
        let store = makeStore()
        let recorder = recorder(store)
        let transcriber = ParallelTranscriber()
        try await recorder.start(transcriber: transcriber, speechModel: "model", app: nil, event: nil, title: nil)
        microphone.play(meetingTone(10, amplitude: 0.2))
        system.play(meetingTone(10, amplitude: 0.4))
        let stopped = await recorder.stop()
        XCTAssertEqual(stopped?.segments.count, 4)
        XCTAssertGreaterThan(transcriber.most, 1)
        XCTAssertLessThanOrEqual(transcriber.most, 4)
    }

    func testAnEventFoundAfterTheStartNamesTheMeeting() async throws {
        let store = makeStore()
        let recorder = recorder(store)
        try await recorder.start(transcriber: SlowMeTranscriber(), speechModel: "model", app: MeetingApp(id: "us.zoom.xos", name: "zoom.us"),
                                 event: nil, title: nil)
        let event = CalendarEvent(id: "e", title: "Planning", start: Date(), end: Date() + 3600, isAllDay: false, attendees: ["Ann"],
                                  joinURL: nil, calendarID: "c", calendarName: "Work", accountName: "Me")
        recorder.attach(event)
        XCTAssertEqual(recorder.meeting?.title, "Planning")
        XCTAssertEqual(store.meetings.first?.event, event)
        let stopped = await recorder.stop()
        XCTAssertEqual(stopped?.title, "Planning")
    }

    func testALiveModelStreamsWhatEachSideSays() async throws {
        let store = makeStore()
        var sessions: [EchoLive] = []
        let recorder = MeetingRecorder(store: store, detector: nil, microphone: { [microphone] in microphone! }, systemAudio: { [system] in system! },
                                       presence: { _ in MeetingPresence(usesMicrophone: nil, isRunning: true) }, checksPermission: false,
                                       live: { let session = EchoLive(); sessions.append(session); return session })
        try await recorder.start(transcriber: SlowMeTranscriber(), speechModel: "model", app: nil, event: nil, title: nil)
        system.play(meetingTone(1, amplitude: 0.4))
        system.play(meetingTone(1, amplitude: 0.4))
        while recorder.live[.them] == nil { await Task.yield() }
        XCTAssertEqual(recorder.live[.them]?.text, "words 2 and more")
        XCTAssertNil(recorder.live[.me])
        await recorder.stop()
        XCTAssertEqual(recorder.live, [:])
        XCTAssertEqual(sessions.map(\.cancelled), [true, true])
    }

    func testLiveTextKeepsTheEndOfTheTranscript() {
        let long = (1...200).map { "word\($0)" }.joined(separator: " ")
        let tail = MeetingLiveText.tail(long)
        XCTAssertLessThanOrEqual(tail.count, MeetingLiveText.length)
        XCTAssertTrue(tail.hasSuffix("word200"))
        XCTAssertTrue(tail.hasPrefix("word"))
        XCTAssertEqual(MeetingLiveText.tail("  short  text "), "short text")
    }

    func testStopFreesTheRecorderWhileTheLastPiecesFinish() async throws {
        let store = makeStore()
        let recorder = recorder(store)
        try await recorder.start(transcriber: ParallelTranscriber(), speechModel: "model", app: nil, event: nil, title: nil)
        microphone.play(meetingTone(5, amplitude: 0.2))
        let stopping = Task { await recorder.stop() }
        while recorder.meeting != nil { await Task.yield() }
        let id = try XCTUnwrap(store.meetings.first?.id)
        // The recorder is free and the meeting shows its remaining work.
        XCTAssertFalse(recorder.isRecording)
        XCTAssertNotNil(store.meeting(id)?.end)
        XCTAssertEqual(store.work[id]?.kind, .transcribing)
        let stopped = await stopping.value
        XCTAssertEqual(stopped?.segments.map(\.text), ["piece"])
        XCTAssertEqual(store.meeting(id)?.segments.count, 1)
        XCTAssertNil(store.work[id])
    }

    func testAMeetingCutOffByAQuitGetsItsAudioBack() throws {
        let store = makeStore()
        let id = UUID()
        let start = Date(timeIntervalSince1970: 1_000_000)
        store.save(Meeting(id: id, title: "Call", start: start))
        // The writer never closed the files, so their headers still say they are empty.
        for speaker in MeetingSpeaker.allCases {
            let writer = try WaveFileWriter(url: store.audioFolder.appendingPathComponent(id.uuidString + "-" + speaker.rawValue + ".wav"))
            try writer.append(meetingTone(speaker == .me ? 2 : 3, amplitude: 0.2))
        }

        let reopened = makeStore()
        reopened.load()
        let meeting = try XCTUnwrap(reopened.meeting(id))
        XCTAssertEqual(meeting.audio.map(\.speaker), [.me, .them])
        XCTAssertEqual(meeting.audio.map(\.duration), [2, 3])
        XCTAssertEqual(meeting.end, start + 3)
        XCTAssertEqual(meeting.warning, MeetingStore.interrupted)
        let wav = try Data(contentsOf: reopened.audioURL(meeting.audio[1]))
        XCTAssertEqual(try Wave.samples(wav).count, 48_000)
    }

    func testOneMeetingAtATime() async throws {
        let store = makeStore()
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
        let store = makeStore()
        let recorder = recorder(store)
        try await recorder.start(transcriber: LoudnessTranscriber(failsAbove: 0.5), speechModel: "model", app: nil, event: nil, title: nil)
        microphone.play(meetingTone(5, amplitude: 0.9))
        microphone.play(meetingTone(5, amplitude: 0.2))
        let stopped = await recorder.stop()
        let meeting = try XCTUnwrap(stopped)
        XCTAssertEqual(meeting.segments.map(\.text), ["peak 0.2"])
        XCTAssertEqual(meeting.warning, "Some parts of the meeting could not be transcribed. too loud")
    }

    func testTheNextCallIsAMeetingOfItsOwn() async throws {
        let store = makeStore()
        let recorder = recorder(store)
        var left: [String] = [], ends: [MeetingEnd] = []
        recorder.onNextCall = { meeting, failure in
            XCTAssertNil(failure)
            left.append(meeting.title)
        }
        recorder.onFinish = { ends.append($1) }
        let chrome = MeetingApp(id: "com.google.Chrome", name: "Google Chrome"), zoom = MeetingApp(id: "us.zoom.xos", name: "Zoom")
        try await recorder.start(transcriber: SlowMeTranscriber(), speechModel: "model", app: chrome, event: nil, title: "First")
        system.play(meetingTone(5, amplitude: 0.4))
        await recorder.nextCall(in: zoom)
        XCTAssertTrue(recorder.isRecording)
        XCTAssertTrue(microphone.running && system.running)
        XCTAssertEqual(recorder.meeting?.app, zoom)
        XCTAssertEqual(recorder.meeting?.segments, [])
        system.play(meetingTone(5, amplitude: 0.6))
        // Without a given app the call stays in the same one.
        await recorder.nextCall()
        XCTAssertEqual(recorder.meeting?.app, zoom)
        _ = await recorder.stop()

        XCTAssertEqual(left, ["First", "Meeting in Zoom"])
        XCTAssertEqual(ends, [.nextCall, .nextCall, .stopped])
        XCTAssertEqual(store.meetings.count, 3)
        let words = Dictionary(uniqueKeysWithValues: store.meetings.map { ($0.start, $0.segments.map(\.text)) }).sorted { $0.key < $1.key }.map(\.value)
        XCTAssertEqual(words, [["peak 0.4"], ["peak 0.6"], []])
        XCTAssertTrue(store.meetings.allSatisfy { $0.end != nil })
    }

    func testANextCallThatCannotBeRecordedIsReported() async throws {
        let store = makeStore()
        let recorder = recorder(store)
        var failure: Error?
        recorder.onNextCall = { failure = $1 }
        try await recorder.start(transcriber: SlowMeTranscriber(), speechModel: "model", app: nil, event: nil, title: "First")
        microphone.failure = MeetingError.microphoneDenied
        await recorder.nextCall()
        XCTAssertNotNil(failure)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertEqual(store.meetings.map(\.title), ["First"])
        XCTAssertNotNil(store.meetings.first?.end)
    }
}
