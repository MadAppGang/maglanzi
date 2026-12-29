import AVFoundation
import XCTest
import MolanziCore
@testable import MolanziVoice

/// Counts calls and how many run at once; can wait until released.
private final class FakeTranscriber: MeetingTranscribing, @unchecked Sendable {
    let maximumConcurrency: Int
    let delay: UInt64
    private let lock = NSLock()
    private var running = 0
    private(set) var mostAtOnce = 0
    private(set) var calls = 0

    init(concurrency: Int, delay: UInt64 = 20_000_000) {
        maximumConcurrency = concurrency
        self.delay = delay
    }

    func transcribe(_ wav: Data) async throws -> String {
        lock.withLock { running += 1; calls += 1; mostAtOnce = max(mostAtOnce, running) }
        defer { lock.withLock { running -= 1 } }
        try await Task.sleep(nanoseconds: delay)
        return String(format: "%.0f s", Double(try Wave.samples(wav).count) / 16_000)
    }
}

private struct FakeDiarizer: MeetingDiarizing {
    func words(_ file: URL, identifySpeakers: Bool) async throws -> [DiarizedWord] {
        [DiarizedWord(text: "Hello", start: 0, end: 0.5, speaker: identifySpeakers ? "a" : nil),
         DiarizedWord(text: " ", start: 0.5, end: 0.5, isSpacing: true),
         DiarizedWord(text: "there.", start: 0.5, end: 1, speaker: identifySpeakers ? "a" : nil),
         DiarizedWord(text: "Yes", start: 1.2, end: 1.6, speaker: identifySpeakers ? "b" : nil)]
    }
}

private struct FakeText: MeetingTextGenerating {
    var answers: [String]
    var transcriptTokens = 100_000
    var modelName = "fake"
    let log = Log()

    final class Log: @unchecked Sendable {
        var prompts: [String] = []
    }

    func generate(system: String, user: String) async throws -> String {
        log.prompts.append(user)
        return answers[min(log.prompts.count - 1, answers.count - 1)]
    }
}

@MainActor
final class MeetingWorkTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-work-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func store() -> MeetingStore {
        let store = MeetingStore(url: folder.appendingPathComponent("meetings.json"))
        store.compactsAudio = false
        return store
    }

    private func savedMeeting(_ store: MeetingStore, pcm: Data, speaker: MeetingSpeaker = .them) throws -> Meeting {
        let track = MeetingAudioTrack(speaker: speaker, fileName: "\(UUID().uuidString)-\(speaker.rawValue).wav", offset: 1)
        let writer = try WaveFileWriter(url: store.audioURL(track))
        try writer.append(pcm)
        try writer.close()
        let meeting = Meeting(title: "Call", start: Date(timeIntervalSince1970: 1_000), end: Date(timeIntervalSince1970: 1_100), audio: [track])
        store.save(meeting)
        return meeting
    }

    // MARK: Old files

    func testOldMeetingsFileStillDecodes() throws {
        let json = """
        [{"id":"E0095C78-DAB7-4647-B091-BF4081EBE3D9","title":"Meeting in Aside","start":817802324.9,"end":817804072.3,
          "app":{"id":"at.studio.AsideBrowser","name":"Aside","isBrowser":false},"speechModel":"scribe_v3_live",
          "audio":[{"fileName":"x-me.wav","offset":0.28,"speaker":"me"}],
          "segments":[{"start":0.4,"end":5.4,"speaker":"them","text":"Hi"}]}]
        """
        let meetings = try JSONDecoder().decode([Meeting].self, from: Data(json.utf8))
        let meeting = try XCTUnwrap(meetings.first)
        XCTAssertNil(meeting.summary)
        XCTAssertEqual(meeting.speakerNames, [:])
        XCTAssertFalse(meeting.titleEdited)
        XCTAssertEqual(meeting.audio.first?.peaks, [])
        XCTAssertEqual(meeting.audio.first?.duration, 0)
        XCTAssertNil(meeting.segments.first?.voice)
        XCTAssertEqual(meeting.segments.first?.speakerKey, "them")
        // And the new fields survive a round trip.
        var changed = meeting
        changed.summary = MeetingSummary(title: "T", overview: "O", created: Date(timeIntervalSince1970: 5))
        changed.speakerNames = ["them-2": "Ann"]
        changed.segments[0].voice = 2
        XCTAssertEqual(try JSONDecoder().decode(Meeting.self, from: JSONEncoder().encode(changed)), changed)
    }

    func testSpeakerNames() {
        let store = store()
        var meeting = Meeting(title: "Call", start: Date(), segments: [
            MeetingSegment(start: 0, end: 1, speaker: .me, text: "a"),
            MeetingSegment(start: 1, end: 2, speaker: .them, text: "b", voice: 1),
            MeetingSegment(start: 2, end: 3, speaker: .them, text: "c", voice: 2),
            MeetingSegment(start: 3, end: 4, speaker: .them, text: "d", voice: 1),
            MeetingSegment(start: 4, end: 5, speaker: .them, text: "e", voice: 2)])
        store.save(meeting)
        XCTAssertEqual(meeting.segments.map(\.speakerKey), ["me", "them", "them-2", "them", "them-2"])
        XCTAssertEqual(meeting.segments.map { store.displayName($0, in: meeting) }, ["Me", "Person 1", "Person 2", "Person 1", "Person 2"])
        // Voices that were not told apart have no number.
        XCTAssertEqual(meeting.displayName(MeetingSegment(start: 0, end: 1, speaker: .them, text: "f")), "Them")
        store.setSpeakerName(meeting.id, key: "them-2", name: " Ann ")
        meeting = store.meeting(meeting.id)!
        // One name covers everything the voice said and nobody else.
        XCTAssertEqual(meeting.segments.map { store.displayName($0, in: meeting) }, ["Me", "Person 1", "Ann", "Person 1", "Ann"])
        store.setSpeakerName(meeting.id, key: "them-2", name: "")
        XCTAssertEqual(store.meeting(meeting.id)?.speakerNames, [:])
        store.rename(meeting.id, title: "New")
        XCTAssertEqual(store.meeting(meeting.id)?.titleEdited, true)
    }

    // MARK: Cutting

    func testCutsAtTheQuietestMomentBetweenFifteenAndThirtySeconds() {
        // Speech with a pause at 22 s and another at 40 s, 60 s in all.
        let pcm = meetingTone(22, amplitude: 0.3) + meetingTone(0.3, amplitude: 0) + meetingTone(17.7, amplitude: 0.3)
            + meetingTone(0.3, amplitude: 0) + meetingTone(19.7, amplitude: 0.3)
        let chunks = MeetingQuietCutter.chunks(pcm, speaker: .them, origin: 2, threshold: 0.004)
        XCTAssertEqual(chunks.count, 3)
        XCTAssertEqual(chunks[0].start, 2, accuracy: 0.01)
        XCTAssertEqual(chunks[0].end, 24, accuracy: 0.01)
        XCTAssertEqual(chunks[1].end, 42, accuracy: 0.01)
        XCTAssertEqual(chunks[2].end, 62, accuracy: 0.01)
        XCTAssertTrue(chunks.allSatisfy { $0.end - $0.start <= 30 })
    }

    func testSilentPiecesAreDropped() {
        let pcm = meetingTone(25, amplitude: 0.3) + meetingTone(30, amplitude: 0.0005) + meetingTone(20, amplitude: 0.3)
        let chunks = MeetingQuietCutter.chunks(pcm, speaker: .them, origin: 0, threshold: 0.004)
        XCTAssertFalse(chunks.isEmpty)
        XCTAssertTrue(chunks.allSatisfy { MeetingAudioFormat.rms($0.pcm) > 0.01 })
    }

    // MARK: Progress, concurrency, cancelling

    func testTranscribingAgainReportsProgressAndKeepsToTheLimit() async throws {
        let store = store()
        let meeting = try savedMeeting(store, pcm: meetingTone(100, amplitude: 0.3))
        let transcriber = FakeTranscriber(concurrency: 4)
        var seen: [MeetingWork] = []
        let watcher = store.$work.sink { if let work = $0[meeting.id] { seen.append(work) } }
        defer { watcher.cancel() }

        try await store.transcribeAgain(meeting.id, speechModel: "m", transcriber: transcriber)
        XCTAssertEqual(transcriber.calls, 5)
        XCTAssertGreaterThan(transcriber.mostAtOnce, 1)
        XCTAssertLessThanOrEqual(transcriber.mostAtOnce, 4)
        XCTAssertEqual(seen.last, MeetingWork(kind: .transcribing, done: 5, total: 5))
        XCTAssertNil(store.work[meeting.id])
        let segments = store.meeting(meeting.id)?.segments ?? []
        XCTAssertEqual(segments.count, 5)
        // Every piece but the rest at the end lasts 15 to 30 s.
        XCTAssertTrue(segments.dropLast().allSatisfy { $0.end - $0.start >= 15 - 0.01 && $0.end - $0.start <= 30 + 0.01 })
        XCTAssertLessThanOrEqual(segments.last.map { $0.end - $0.start } ?? 0, 30)
        XCTAssertEqual(segments.map { $0.end - $0.start }.reduce(0, +), 100, accuracy: 0.01)
    }

    func testLocalModelsRunOneAtATime() async throws {
        let store = store()
        let meeting = try savedMeeting(store, pcm: meetingTone(70, amplitude: 0.3))
        let transcriber = FakeTranscriber(concurrency: 1)
        try await store.transcribeAgain(meeting.id, speechModel: "m", transcriber: transcriber)
        XCTAssertEqual(transcriber.mostAtOnce, 1)
        XCTAssertEqual(PresetTranscriber(preset: DictationPreset(speechProvider: .local, speechModel: "x")).maximumConcurrency, 1)
        XCTAssertEqual(PresetTranscriber(preset: DictationPreset(speechProvider: .elevenLabs, speechModel: "scribe_v3")).maximumConcurrency, 4)
    }

    func testCancellingKeepsTheEarlierTranscript() async throws {
        let store = store()
        var meeting = try savedMeeting(store, pcm: meetingTone(200, amplitude: 0.3))
        meeting.segments = [MeetingSegment(start: 0, end: 1, speaker: .them, text: "before")]
        store.save(meeting)
        let transcriber = FakeTranscriber(concurrency: 1, delay: 200_000_000)
        let job = Task { try await store.transcribeAgain(meeting.id, speechModel: "m", transcriber: transcriber) }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(store.work[meeting.id]?.kind, .transcribing)
        store.cancelWork(meeting.id)
        do {
            try await job.value
            XCTFail("expected cancellation")
        } catch is CancellationError {}
        XCTAssertNil(store.work[meeting.id])
        XCTAssertEqual(store.meeting(meeting.id)?.segments.map(\.text), ["before"])
        XCTAssertLessThan(transcriber.calls, 7)
    }

    // MARK: Models

    func testStreamingModelsBecomeTheirRecordingModels() throws {
        XCTAssertEqual(try MeetingSpeech.batchPreset(DictationPreset(speechProvider: .elevenLabs, speechModel: "scribe_v3_live")).speechModel, "scribe_v3")
        XCTAssertEqual(try MeetingSpeech.batchPreset(DictationPreset(speechProvider: .google, speechModel: "gemini-3.5-transcribe-live")).speechModel,
                       "gemini-3.5-transcribe")
        XCTAssertThrowsError(try MeetingSpeech.batchPreset(DictationPreset(speechProvider: .openAI, speechModel: "gpt-realtime"))) {
            XCTAssertEqual($0 as? MeetingError, .streamingModel("gpt-realtime"))
        }
        XCTAssertTrue(MeetingStore.canIdentifySpeakers(DictationPreset(speechProvider: .elevenLabs, speechModel: "scribe_v3_live")))
        XCTAssertTrue(MeetingStore.canIdentifySpeakers(DictationPreset(speechProvider: .deepgram, speechModel: "nova-3")))
        XCTAssertFalse(MeetingStore.canIdentifySpeakers(DictationPreset(speechProvider: .openAI, speechModel: "gpt-transcribe")))
    }

    // MARK: Speakers

    func testElevenLabsWordsBecomeSegmentsByVoice() throws {
        let json = """
        {"text":"...","words":[
          {"text":"Hello","start":0.1,"end":0.4,"type":"word","speaker_id":"speaker_0"},
          {"text":" ","start":0.4,"end":0.5,"type":"spacing","speaker_id":"speaker_0"},
          {"text":"team.","start":0.5,"end":0.9,"type":"word","speaker_id":"speaker_0"},
          {"text":"(laughs)","start":0.9,"end":1.0,"type":"audio_event","speaker_id":"speaker_0"},
          {"text":"Hi","start":1.1,"end":1.3,"type":"word","speaker_id":"speaker_1"},
          {"text":" ","start":1.3,"end":1.3,"type":"spacing","speaker_id":"speaker_1"},
          {"text":"all","start":1.3,"end":1.5,"type":"word","speaker_id":"speaker_1"},
          {"text":"Later","start":4.0,"end":4.4,"type":"word","speaker_id":"speaker_1"},
          {"text":"Back","start":4.5,"end":4.8,"type":"word","speaker_id":"speaker_0"}]}
        """
        let words = try ElevenLabsDiarizer.parse(Data(json.utf8))
        let segments = MeetingTurns.segments(words, speaker: .them, offset: 10, identified: true)
        XCTAssertEqual(segments.map(\.text), ["Hello team.", "Hi all", "Later", "Back"])
        XCTAssertEqual(segments.map(\.voice), [1, 2, 2, 1])
        XCTAssertEqual(segments.map(\.speakerKey), ["them", "them-2", "them-2", "them"])
        XCTAssertEqual(segments[0].start, 10.1, accuracy: 0.001)
        XCTAssertEqual(segments[1].end, 11.5, accuracy: 0.001)

        let mine = MeetingTurns.segments(words, speaker: .me, offset: 0, identified: false)
        XCTAssertTrue(mine.allSatisfy { $0.voice == nil })
        XCTAssertEqual(mine.map(\.text), ["Hello team. Hi all", "Later Back"])
    }

    func testDeepgramWordsCarryTheirSpeaker() throws {
        let json = """
        {"results":{"channels":[{"alternatives":[{"words":[
          {"word":"hello","punctuated_word":"Hello,","start":0,"end":0.3,"speaker":0},
          {"word":"you","punctuated_word":"you.","start":0.3,"end":0.5,"speaker":0},
          {"word":"yes","punctuated_word":"Yes.","start":0.6,"end":0.9,"speaker":1}]}]}]}}
        """
        let segments = MeetingTurns.segments(try DeepgramDiarizer.parse(Data(json.utf8)), speaker: .them, offset: 0, identified: true)
        XCTAssertEqual(segments.map(\.text), ["Hello, you.", "Yes."])
        XCTAssertEqual(segments.map(\.voice), [1, 2])
    }

    func testIdentifyingSpeakersKeepsTheMicrophoneOneVoice() async throws {
        let store = store()
        let me = MeetingAudioTrack(speaker: .me, fileName: "s-me.wav", offset: 0)
        let them = MeetingAudioTrack(speaker: .them, fileName: "s-them.wav", offset: 3)
        for track in [me, them] {
            let writer = try WaveFileWriter(url: store.audioURL(track))
            try writer.append(meetingTone(2, amplitude: 0.3))
            try writer.close()
        }
        let meeting = Meeting(title: "Call", start: Date(), end: Date(), audio: [me, them])
        store.save(meeting)
        try await store.identifySpeakersAgain(meeting.id, speechModel: "scribe_v3", diarizer: FakeDiarizer())
        let segments = try XCTUnwrap(store.meeting(meeting.id)?.segments)
        XCTAssertEqual(segments.map(\.speakerKey), ["me", "them", "them-2"])
        XCTAssertEqual(segments.map(\.start), [0, 3, 4.2])
    }

    // MARK: Summary

    func testSummaryJSONIsReadLeniently() {
        let fenced = """
        <think>planning</think>Here you go:
        ```json
        {"title": "Launch plan", "overview": "We planned the launch.", "topics": ["Dates", "Budget",],
         "outcomes": "- Ship in May\\n- Hire one designer", "action_items": [{"owner": "Ann", "task": "Book the venue"}]}
        ```
        """
        let draft = MeetingSummarizer.Draft.parse(fenced)
        XCTAssertEqual(draft?.title, "Launch plan")
        XCTAssertEqual(draft?.topics, ["Dates", "Budget"])
        XCTAssertEqual(draft?.outcomes, ["Ship in May", "Hire one designer"])
        XCTAssertEqual(draft?.actionItems, ["Ann: Book the venue"])
        XCTAssertNil(MeetingSummarizer.Draft.parse("I cannot summarize this."))
        XCTAssertNil(MeetingSummarizer.Draft.parse("{\"title\": \"x\"}"))
    }

    func testSummarizingRetriesOnceAndTitlesTheMeeting() async throws {
        let store = store()
        let meeting = Meeting(title: "Meeting in Zoom", start: Date(), end: Date(), segments: [
            MeetingSegment(start: 65, end: 70, speaker: .them, text: "Let's ship in May.", voice: 2)])
        store.save(meeting)
        store.setSpeakerName(meeting.id, key: "them-2", name: "Ann")
        let text = FakeText(answers: ["Sure! Here is a summary.", #"{"title":"Release date","overview":"May release.","topics":[],"outcomes":["Ship in May"],"actionItems":[]}"#])
        try await store.summarize(meeting.id, generator: text)
        let result = try XCTUnwrap(store.meeting(meeting.id))
        XCTAssertEqual(text.log.prompts.count, 2)
        XCTAssertTrue(text.log.prompts[0].contains("[1:05] Ann: Let's ship in May."))
        XCTAssertEqual(result.summary?.outcomes, ["Ship in May"])
        XCTAssertEqual(result.summary?.model, "fake")
        XCTAssertEqual(result.title, "Release date")
        XCTAssertNil(store.work[meeting.id])
    }

    func testAnEventKeepsItsTitleAndLongTranscriptsAreSummarizedInParts() async throws {
        let store = store()
        let event = CalendarEvent(id: "e", title: "Weekly sync", start: Date(), end: Date(), attendees: ["Ann", "Bob"])
        let segments = (0..<40).map { MeetingSegment(start: Double($0) * 10, end: Double($0) * 10 + 5, speaker: .me, text: String(repeating: "word ", count: 20)) }
        let meeting = Meeting(title: "Weekly sync", start: Date(), end: Date(), event: event, segments: segments)
        store.save(meeting)
        let answer = #"{"title":"Other","overview":"Talked.","topics":["A"],"outcomes":[],"actionItems":[]}"#
        let text = FakeText(answers: [answer], transcriptTokens: 1_000)
        try await store.summarize(meeting.id, generator: text)
        // 4,000 characters of transcript in parts of at most 3,000, then one merge.
        XCTAssertEqual(text.log.prompts.count, 3)
        XCTAssertTrue(text.log.prompts[0].contains("Invited: Ann, Bob"))
        XCTAssertEqual(store.meeting(meeting.id)?.summary?.title, "Weekly sync")
        XCTAssertEqual(store.meeting(meeting.id)?.title, "Weekly sync")
    }

    func testSummaryNeedsATextModel() async {
        let store = store()
        let meeting = Meeting(title: "x", start: Date())
        store.save(meeting)
        do {
            try await store.summarize(meeting.id, preset: DictationPreset(speechProvider: .openAI, speechModel: "gpt-transcribe"))
            XCTFail("expected a failure")
        } catch { XCTAssertEqual(error as? MeetingError, .noTextModel) }
    }

    // MARK: Compact audio

    func testRecordingsBecomeCompactAudio() async throws {
        let store = MeetingStore(url: folder.appendingPathComponent("meetings.json"))
        store.compactsAudio = false
        let meeting = try savedMeeting(store, pcm: meetingTone(12, amplitude: 0.4) + meetingTone(3, amplitude: 0))
        let wave = store.audioURL(meeting.audio[0])
        store.compactsAudio = true
        store.compactAudio()
        for _ in 0..<200 where store.meeting(meeting.id)?.audio[0].fileName.hasSuffix(".m4a") != true {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        while store.work[meeting.id] != nil { try await Task.sleep(nanoseconds: 20_000_000) }
        let track = try XCTUnwrap(store.meeting(meeting.id)?.audio[0])
        XCTAssertTrue(track.fileName.hasSuffix(".m4a"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: wave.path))
        XCTAssertEqual(track.duration, 15, accuracy: 0.01)
        XCTAssertEqual(track.peaks.count, 400)
        XCTAssertGreaterThan(track.peaks[10], 90)
        XCTAssertEqual(track.peaks[390], 0)
        // Far smaller than the 480 kB WAV, and it decodes to 16 kHz PCM of the same length.
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: store.audioURL(track).path)[.size] as? Int)
        XCTAssertLessThan(size, 100_000)
        let pcm = try MeetingAudioFile.pcm(store.audioURL(track))
        XCTAssertEqual(MeetingAudioFormat.seconds(pcm), 15, accuracy: 0.15)

        // Transcribing again reads the compact file.
        try await store.transcribeAgain(meeting.id, speechModel: "m", transcriber: FakeTranscriber(concurrency: 4))
        XCTAssertEqual(store.meeting(meeting.id)?.segments.count, 1)
    }

    func testWorkStartedDuringCompactionWaitsForItAndRuns() async throws {
        let store = MeetingStore(url: folder.appendingPathComponent("meetings.json"))
        store.compactsAudio = false
        let meeting = try savedMeeting(store, pcm: meetingTone(12, amplitude: 0.4))
        store.compactsAudio = true
        store.compactAudio()
        while store.work[meeting.id]?.kind != .compressing { await Task.yield() }
        // Starting while the recording is converted waits for the conversion, then runs.
        try await store.transcribeAgain(meeting.id, speechModel: "m", transcriber: FakeTranscriber(concurrency: 4))
        XCTAssertEqual(store.meeting(meeting.id)?.segments.count, 1)
        XCTAssertTrue(store.meeting(meeting.id)?.audio[0].fileName.hasSuffix(".m4a") == true)
    }

    // MARK: System audio buffers

    func testTapReaderMixesChannelsAndUsesTheLastBuffer() {
        let reader = TapAudioReader(sampleRate: 96_000)
        let list = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(list.unsafeMutablePointer) }
        var other: [Float] = [9, 9, 9, 9]
        var tap: [Float] = [0.2, 0.4, -0.2, -0.4, 1, 0]   // three stereo frames
        other.withUnsafeMutableBytes { raw in
            list[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(raw.count), mData: raw.baseAddress)
            tap.withUnsafeMutableBytes { tapRaw in
                list[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(tapRaw.count), mData: tapRaw.baseAddress)
                let mono = reader.mono(list)
                XCTAssertEqual(mono.count, 3)
                XCTAssertEqual(mono[0], 0.3, accuracy: 0.0001)
                XCTAssertEqual(mono[1], -0.3, accuracy: 0.0001)
                XCTAssertEqual(mono[2], 0.5, accuracy: 0.0001)
            }
        }
    }

    func testTapReaderConvertsAtTheDeviceRate() {
        // One second at 96 kHz must become one second at 16 kHz, whatever the tap claims.
        let reader = TapAudioReader(sampleRate: 96_000)
        var total = 0
        let cycle = (0..<512).map { Float(sin(Double($0) * 0.05)) * 0.5 }
        for _ in 0..<(96_000 / 512) { total += reader.convert(cycle)?.count ?? 0 }
        XCTAssertEqual(Double(total) / 32_000, 1, accuracy: 0.02)
    }

    func testTapReaderCorrectsARateTheClockDisagreesWith() {
        let reader = TapAudioReader(sampleRate: 48_000)
        var time = 0.0
        for _ in 0..<500 {
            reader.measure(frames: 512, at: time)
            time += 512.0 / 96_000
        }
        XCTAssertEqual(reader.sampleRate, 96_000)
        reader.setSampleRate(44_100)
        XCTAssertEqual(reader.sampleRate, 44_100)
    }

    func testTapReaderTellsTheTwoCommonRatesApart() {
        for (claimed, real) in [(44_100.0, 48_000.0), (48_000, 44_100), (88_200, 96_000)] {
            let reader = TapAudioReader(sampleRate: claimed)
            var time = 0.0
            for _ in 0..<Int(5 * real / 512) {
                reader.measure(frames: 512, at: time)
                time += 512 / real
            }
            XCTAssertEqual(reader.sampleRate, real)
        }
    }

    func testTapReaderKeepsTheRateWhenACountIsOffOnce() {
        let reader = TapAudioReader(sampleRate: 48_000)
        var time = 0.0
        for cycle in 0..<1_500 {
            // A tenth of the cycles in one count go missing under load.
            if !(200..<400).contains(cycle) || cycle % 10 != 0 { reader.measure(frames: 512, at: time) }
            time += 512.0 / 48_000
            XCTAssertEqual(reader.sampleRate, 48_000)
        }
    }

    func testAChannelLongerThanTheMeetingIsReported() {
        let tracks = [MeetingAudioTrack(speaker: .me, fileName: "a", offset: 0, duration: 1_747),
                      MeetingAudioTrack(speaker: .them, fileName: "b", offset: 0, duration: 3_478)]
        XCTAssertNotNil(MeetingRecorder.lengthWarning(tracks, meetingLength: 1_747))
        XCTAssertNil(MeetingRecorder.lengthWarning(Array(tracks.prefix(1)), meetingLength: 1_747))
    }
}
