import AVFoundation
import XCTest
@testable import MolanziCore
@testable import MolanziVoice

/// Replays provider messages as the client sends its own.
private final class FakeSocket: LiveSocket, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    private var continuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var iterator: AsyncThrowingStream<Data, Error>.Iterator
    private let reply: (String) -> [String]
    let closeReason: String?
    private(set) var closed = 0

    init(greeting: [String] = [], closeReason: String? = nil, reply: @escaping (String) -> [String]) {
        self.reply = reply
        self.closeReason = closeReason
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: Data.self)
        iterator = stream.makeAsyncIterator()
        self.continuation = continuation
        greeting.forEach { continuation.yield(Data($0.utf8)) }
    }
    var sent: [String] { lock.lock(); defer { lock.unlock() }; return log }
    func push(_ text: String) { continuation?.yield(Data(text.utf8)) }
    func drop() { continuation?.finish(throwing: URLError(.networkConnectionLost)) }
    func send(_ text: String) async throws {
        record(text)
        reply(text).forEach(push)
    }
    private func record(_ text: String) { lock.lock(); log.append(text); lock.unlock() }
    func receive() async throws -> Data {
        guard let data = try await iterator.next() else { throw URLError(.networkConnectionLost) }
        return data
    }
    func close() { closed += 1; continuation?.finish() }
}

private final class StreamRecorder: VoiceRecording {
    var onAudio: ((Data) -> Void)?
    func start() throws { onAudio?(Data(repeating: 1, count: 4_000)) }
    func stop() -> Data? { Data(repeating: 1, count: 4_044) }
}

private struct BatchBackend: VoiceBackend {
    var text = "from recording"
    func transcribe(_ audio: Data, preset: DictationPreset) async throws -> String { text }
    func rewrite(_ text: String, preset: DictationPreset, onPartial: @escaping @Sendable (String) -> Void) async throws -> RewriteResult {
        RewriteResult(text: text)
    }
}

private struct StreamingBackend: VoiceBackend {
    func transcribe(_ audio: Data, preset: DictationPreset) async throws -> String { "" }
    func rewrite(_ text: String, preset: DictationPreset, onPartial: @escaping @Sendable (String) -> Void) async throws -> RewriteResult {
        onPartial("Hel")
        return RewriteResult(text: "Hello.", usage: "2 input tokens")
    }
}

private final class EchoBackend: VoiceBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [String] = []
    private var failures: Int
    private var stops = 0
    private let delay: Double
    init(failures: Int = 0, delay: Double = 0.02) { self.failures = failures; self.delay = delay }
    var requests: [String] { lock.withLock { log } }
    var cancelled: Int { lock.withLock { stops } }
    func transcribe(_ audio: Data, preset: DictationPreset) async throws -> String { "" }
    func rewrite(_ text: String, preset: DictationPreset, onPartial: @escaping @Sendable (String) -> Void) async throws -> RewriteResult {
        let fails = lock.withLock { () -> Bool in
            log.append(text)
            failures -= 1
            return failures >= 0
        }
        if fails { throw VoiceError.provider("busy") }
        do { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) } catch {
            lock.withLock { stops += 1 }
            throw error
        }
        onPartial("<" + text)
        return RewriteResult(text: "<" + text + ">")
    }
}

private struct FailingBackend: VoiceBackend {
    func transcribe(_ audio: Data, preset: DictationPreset) async throws -> String { throw VoiceError.provider("broken") }
    func rewrite(_ text: String, preset: DictationPreset, onPartial: @escaping @Sendable (String) -> Void) async throws -> RewriteResult {
        throw VoiceError.provider("unused")
    }
}

private final class ProgressLog: @unchecked Sendable {
    private let lock = NSLock()
    private var progressValues: [DictationProgress] = []
    private var resultValues: [DictationResult] = []
    private var stepValues: [DictationStep] = []
    var progress: [DictationProgress] { lock.lock(); defer { lock.unlock() }; return progressValues }
    var results: [DictationResult] { lock.lock(); defer { lock.unlock() }; return resultValues }
    var steps: [DictationStep] { lock.lock(); defer { lock.unlock() }; return stepValues }
    private func locked(_ body: () -> Void) { lock.lock(); body(); lock.unlock() }
    var observer: DictationObserver {
        DictationObserver(onProgress: { value in self.locked { self.progressValues.append(value) } },
                          onResult: { value in self.locked { self.resultValues.append(value) } },
                          onStep: { _, value in self.locked { self.stepValues.append(value) } })
    }
}

final class LiveTests: XCTestCase {
    private let gemini = DictationPreset(speechProvider: .google, speechModel: "gemini-3.5-transcribe-live", dictionary: ["Olanzi"])
    private let eleven = DictationPreset(speechProvider: .elevenLabs, speechModel: "scribe_v3_live", dictionary: ["Vibe Key", "C++"])
    private let fast = LiveSession.Timing(ready: 0.5, drain: 0.05, emptyDrain: 0.1, quiet: 0.3, final: 0.8)
    private let ready = #"{"setupComplete":{}}"#

    private func session(_ preset: DictationPreset, _ socket: FakeSocket) -> LiveSession {
        LiveSession(dialect: LiveDialects.make(preset)!, timing: fast, connect: { _ in socket }, key: { "secret" })
    }
    private func transcript(_ text: String) -> String { #"{"serverContent":{"inputTranscription":{"text":"\#(text)"}}}"# }
    private let turn = #"{"serverContent":{"turnComplete":true,"interactionStatus":"IDLE"}}"#

    func testOnlyLiveModelsStream() {
        XCTAssertNotNil(LiveDialects.make(gemini))
        XCTAssertNotNil(LiveDialects.make(eleven))
        XCTAssertNil(LiveDialects.make(DictationPreset()))
        XCTAssertNil(LiveDialects.make(DictationPreset(speechProvider: .google, speechModel: "gemini-3.8-live")))
        XCTAssertEqual(VoiceModelCatalog.recordingModel("gemini-3.5-transcribe-live"), "gemini-3.5-transcribe")
        XCTAssertEqual(VoiceModelCatalog.recordingModel("scribe_v3_live"), "scribe_v3")
        XCTAssertEqual(VoiceModelCatalog.recordingModel("whisper-1"), "whisper-1")
    }

    func testGeminiSendsSetupPushToTalkAndAudioInOrder() async throws {
        let socket = FakeSocket { text in
            if text.contains("setup") { return [self.ready] }
            return text.contains("activityEnd") ? [self.transcript("Hello."), self.turn] : []
        }
        let session = session(gemini, socket)
        session.start()
        session.send(Data(count: 2_000))
        session.send(Data(count: 2_000))
        session.send(Data(count: 10))
        let text = try await session.finish()
        XCTAssertEqual(text, "Hello.")
        let sent = socket.sent
        XCTAssertEqual(sent.count, 5)
        XCTAssertEqual(sent[0], #"{"setup":{"generationConfig":{"responseModalities":["TEXT"]},"inputAudioTranscription":{"customVocabulary":["Olanzi"],"mode":"SMART"},"model":"models/gemini-3.5-transcribe-live","realtimeInputConfig":{"automaticActivityDetection":{"disabled":true}}}}"#)
        XCTAssertEqual(sent[1], #"{"realtimeInput":{"activityStart":{}}}"#)
        XCTAssertTrue(sent[2].contains(#""mimeType":"audio/pcm;rate=16000""#))
        XCTAssertTrue(sent[3].contains(Data(count: 10).base64EncodedString()))
        XCTAssertEqual(sent[4], #"{"realtimeInput":{"activityEnd":{}}}"#)
    }

    func testSmartReplacesAndVerbatimAppends() throws {
        var smart = GeminiLive(gemini)
        var preset = gemini
        preset.smartFormatting = false
        var verbatim = GeminiLive(preset)
        for text in ["One.", "One. Two."] { _ = try smart.receive(Data(transcript(text).utf8)) }
        for text in ["One.", " Two."] { _ = try verbatim.receive(Data(transcript(text).utf8)) }
        XCTAssertEqual(smart.text, "One. Two.")
        XCTAssertEqual(verbatim.text, "One. Two.")
        _ = try smart.receive(Data(#"{"serverContent":{"interimInputTranscription":{"text":"delete that"}}}"#.utf8))
        XCTAssertEqual(smart.text, "One. Two.")
        _ = try smart.receive(Data(#"{"serverContent":{"inputTranscription":{}}}"#.utf8))
        XCTAssertEqual(smart.text, "")
    }

    func testTextThatArrivesAfterCompletionIsKept() async throws {
        let socket = FakeSocket { text in text.contains("setup") ? [self.ready] : text.contains("activityEnd") ? [self.turn] : [] }
        let session = session(gemini, socket)
        session.start()
        Task { try? await Task.sleep(nanoseconds: 80_000_000); socket.push(self.transcript("Late.")) }
        let text = try await session.finish()
        XCTAssertEqual(text, "Late.")
    }

    func testCompletionBeforeTheEndOfSpeechIsNotFinal() async throws {
        let socket = FakeSocket { text in
            if text.contains("setup") { return [self.ready, self.transcript("First."), self.turn] }
            return text.contains("activityEnd") ? [self.transcript("First. Second."), self.turn] : []
        }
        let session = session(gemini, socket)
        session.start()
        try await Task.sleep(nanoseconds: 250_000_000)
        let text = try await session.finish()
        XCTAssertEqual(text, "First. Second.")
    }

    func testSilenceIsAnEmptyTranscript() async throws {
        let socket = FakeSocket(greeting: [#"{"message_type":"session_started"}"#]) { text in
            text.contains(#""commit":true"#) ? [#"{"message_type":"committed_transcript","text":""}"#] : []
        }
        let session = session(eleven, socket)
        session.start()
        let text = try await session.finish()
        XCTAssertEqual(text, "")
    }

    func testElevenLabsJoinsCommittedSegments() async throws {
        let socket = FakeSocket(greeting: [#"{"message_type":"session_started"}"#, #"{"message_type":"committed_transcript","text":"One."}"#]) { text in
            text.contains(#""commit":true"#) ? [#"{"message_type":"partial_transcript","text":"x"}"#, #"{"message_type":"committed_transcript","text":"Two."}"#] : []
        }
        let session = session(eleven, socket)
        session.start()
        session.send(Data(count: 4_000))
        let text = try await session.finish()
        XCTAssertEqual(text, "One. Two.")
        XCTAssertTrue(socket.sent.last!.contains(#""audio_base_64":"","commit":true"#))
        XCTAssertGreaterThan(socket.closed, 0)
    }

    func testElevenLabsRequestKeepsTheKeyOutOfTheAddress() throws {
        let request = try ElevenLabsLive(eleven).request(key: "secret", endpoint: nil)
        XCTAssertEqual(request.url?.absoluteString, "wss://api.elevenlabs.io/v1/speech-to-text/realtime?model_id=scribe_v3_live&audio_format=pcm_16000&commit_strategy=manual&no_verbatim=true&keyterms=Vibe%20Key&keyterms=C%2B%2B")
        XCTAssertEqual(request.value(forHTTPHeaderField: "xi-api-key"), "secret")
        var many = eleven
        many.dictionary = (0..<90).map { "term \($0)" }
        let query = try ElevenLabsLive(many).request(key: "k", endpoint: nil).url!.query!
        XCTAssertEqual(query.components(separatedBy: "keyterms=").count - 1, 50)
    }

    func testProviderErrorsAndDroppedConnectionsThrow() async {
        let error = FakeSocket { _ in [#"{"error":{"message":"no access"}}"#] }
        let refused = session(gemini, error)
        refused.start()
        await assertThrows("no access") { try await refused.finish() }

        let dropped = FakeSocket(closeReason: "API key secret not valid") { _ in [] }
        let lost = session(gemini, dropped)
        lost.start()
        dropped.drop()
        await assertThrows("API key ••• not valid") { try await lost.finish() }

        let silent = session(gemini, FakeSocket { _ in [] })
        silent.start()
        await assertThrows("The live connection did not start in time.") { try await silent.finish() }

        let stuck = session(gemini, FakeSocket { $0.contains("setup") ? [self.ready] : [] })
        stuck.start()
        await assertThrows("The live connection did not return the final text in time.") { try await stuck.finish() }
    }

    private func assertThrows(_ message: String, _ body: () async throws -> String) async {
        do { let text = try await body(); XCTFail("got " + text) } catch { XCTAssertEqual(error.localizedDescription, message) }
    }

    private func finished(_ job: VoiceDictationJob) async {
        for _ in 0..<300 {
            switch job.state {
            case .finished, .failed: return
            case .recording, .processing: try? await Task.sleep(nanoseconds: 10_000_000)
            }
        }
    }

    func testJobUsesLiveTextAndFallsBackToTheRecording() async {
        let good = FakeSocket { text in
            text.contains("setup") ? [self.ready] : text.contains("activityEnd") ? [self.transcript("Live."), self.turn] : []
        }
        let bad = FakeSocket { _ in [#"{"error":{"message":"no access"}}"#] }
        for (socket, text, warned) in [(good, "Live.", false), (bad, "from recording", true)] {
            let job = VoiceDictationJob(preset: gemini, backend: BatchBackend(), recorder: StreamRecorder(),
                                        live: session(gemini, socket), minimumBytes: 10, playsSounds: false)
            job.begin(authorized: true)
            job.finish()
            await finished(job)
            XCTAssertEqual(job.state, .finished(text))
            XCTAssertEqual(job.warning?.contains("no access") == true, warned)
        }
        XCTAssertTrue(good.sent.contains { $0.contains("audio/pcm") })
    }

    func testJobRecordsEveryStageInOrder() async {
        let interim = #"{"serverContent":{"interimInputTranscription":{"text":"hel"}}}"#
        let socket = FakeSocket { text in
            if text.contains("setup") { return [self.ready, interim] }
            return text.contains("activityEnd") ? [self.transcript("hello"), self.turn] : []
        }
        let log = ProgressLog()
        var preset = gemini
        preset.textProvider = .openAI
        preset.textModel = "m"
        preset.instructions = "Be brief."
        preset.correctsEarly = false
        let job = VoiceDictationJob(preset: preset, backend: StreamingBackend(), recorder: StreamRecorder(), live: session(preset, socket),
                                    minimumBytes: 10, playsSounds: false, observer: log.observer)
        job.begin(authorized: true)
        try? await Task.sleep(nanoseconds: 200_000_000)
        job.finish()
        await finished(job)
        job.delivered("Pasted")
        let steps = log.results.first?.steps ?? []
        XCTAssertEqual(steps.map(\.kind), [.recording, .connected, .hearing, .released, .sentAudio, .hearing, .transcript,
                                           .sentInstructions, .sentText, .correcting, .corrected, .usage])
        XCTAssertEqual(steps.map(\.at), steps.map(\.at).sorted())
        func text(_ kind: DictationStep.Kind) -> String? { steps.last { $0.kind == kind }?.text }
        XCTAssertTrue(text(.sentAudio)!.contains("gemini-3.5-transcribe-live · smart · dictionary: Olanzi"))
        XCTAssertTrue(text(.sentInstructions)!.contains("Be brief.") && text(.sentInstructions)!.contains("Olanzi"))
        XCTAssertEqual(text(.sentText), "hello")
        XCTAssertEqual(text(.corrected), "Hello.")
        XCTAssertEqual(log.steps.map(\.kind), [.delivered])
        XCTAssertFalse(steps.contains { $0.text.contains("secret") })
        XCTAssertTrue(log.progress.contains { $0.interim == "hel" && $0.phase == .recording })
        XCTAssertTrue(log.progress.contains { $0.correction == "Hel" && $0.phase == .correcting })
        XCTAssertEqual(log.progress.last?.phase, .finished)
        XCTAssertEqual(Set(log.progress.map(\.id)).count, 1)
        let delays = DictationDelays(steps + log.steps)
        XCTAssertNotNil(delays.connect); XCTAssertNotNil(delays.firstWords); XCTAssertNotNil(delays.transcriptAfterRelease)
        XCTAssertNotNil(delays.firstCorrection); XCTAssertNotNil(delays.correction); XCTAssertNotNil(delays.total)
    }

    private func earlyJob(final: String, _ backend: EchoBackend, _ log: ProgressLog) -> VoiceDictationJob {
        let interim = #"{"serverContent":{"interimInputTranscription":{"text":"hello"}}}"#
        let socket = FakeSocket { text in
            if text.contains("setup") { return [self.ready, interim] }
            return text.contains("activityEnd") ? [self.transcript(final), self.turn] : []
        }
        var preset = gemini
        preset.textProvider = .openAI
        preset.textModel = "m"
        return VoiceDictationJob(preset: preset, backend: backend, recorder: StreamRecorder(), live: session(preset, socket),
                                 minimumBytes: 10, playsSounds: false, observer: log.observer, early: .init(pause: 0.05, gap: 0.1))
    }

    func testEarlyCorrectionOfTheFinalTextIsUsed() async {
        let log = ProgressLog(), backend = EchoBackend()
        let job = earlyJob(final: "hello", backend, log)
        job.begin(authorized: true)
        try? await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(backend.requests, ["hello"])
        XCTAssertTrue(log.progress.contains { $0.phase == .recording && $0.correction == "<hello>" })
        job.finish()
        await finished(job)
        XCTAssertEqual(job.state, .finished("<hello>"))
        XCTAssertEqual(backend.requests, ["hello"])
        let steps = log.results.first?.steps ?? []
        XCTAssertEqual(steps.map(\.at), steps.map(\.at).sorted())
        XCTAssertEqual(steps.filter { $0.kind == .sentText }.count, 1)
        XCTAssertLessThan(steps.first { $0.kind == .corrected }!.at, steps.first { $0.kind == .released }!.at)
        let stages = job.progress.stages
        XCTAssertEqual(stages.map(\.kind), [.record, .transcribe, .correct])
        XCTAssertFalse(stages.contains { $0.end == nil || $0.dropped })
    }

    func testEarlyCorrectionOfOtherWordsIsReplaced() async {
        let log = ProgressLog(), backend = EchoBackend()
        let job = earlyJob(final: "hello there", backend, log)
        job.begin(authorized: true)
        try? await Task.sleep(nanoseconds: 300_000_000)
        job.finish()
        await finished(job)
        XCTAssertEqual(job.state, .finished("<hello there>"))
        XCTAssertEqual(backend.requests, ["hello", "hello there"])
        XCTAssertEqual(log.results.first?.steps.last { $0.kind == .sentText }?.text, "hello there")
        XCTAssertEqual(job.progress.stages.filter { $0.kind == .correct }.map(\.dropped), [true, false])
    }

    func testFailedEarlyCorrectionIsSentAgainOnce() async {
        let log = ProgressLog(), backend = EchoBackend(failures: 1)
        let job = earlyJob(final: "hello", backend, log)
        job.begin(authorized: true)
        try? await Task.sleep(nanoseconds: 300_000_000)
        job.finish()
        await finished(job)
        XCTAssertEqual(job.state, .finished("<hello>"))
        XCTAssertEqual(backend.requests, ["hello", "hello"])
        XCTAssertNil(job.warning)
    }

    func testCancelledDictationStopsTheEarlyCorrection() async {
        let log = ProgressLog(), backend = EchoBackend(delay: 5)
        let job = earlyJob(final: "hello", backend, log)
        job.begin(authorized: true)
        try? await Task.sleep(nanoseconds: 300_000_000)
        job.cancel()
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(backend.cancelled, 1)
        XCTAssertNil(job.result)
    }

    func testFailedDictationIsReportedWithItsStages() async {
        let log = ProgressLog()
        let job = VoiceDictationJob(preset: DictationPreset(), backend: FailingBackend(), recorder: StreamRecorder(),
                                    minimumBytes: 10, playsSounds: false, observer: log.observer)
        job.begin(authorized: true)
        job.finish()
        await finished(job)
        XCTAssertEqual(log.results.map(\.failure), ["broken"])
        XCTAssertEqual(log.results.first?.steps.last?.kind, .failed)
        XCTAssertEqual(log.progress.last?.phase, .failed("broken"))
    }

    func testEmptyAndShortRecordingsExplainThemselves() async {
        func run(_ audio: Data, minimum: Int) async -> (DictationState, DictationResult?) {
            let log = ProgressLog()
            final class Recorder: VoiceRecording {
                let audio: Data
                init(_ audio: Data) { self.audio = audio }
                var source: String? { "Test Mic" }
                func start() throws {}
                func stop() -> Data? { audio }
            }
            let job = VoiceDictationJob(preset: DictationPreset(), backend: StreamingBackend(), recorder: Recorder(audio),
                                        minimumBytes: minimum, playsSounds: false, observer: log.observer)
            job.begin(authorized: true)
            job.finish()
            await finished(job)
            return (job.state, log.results.first)
        }
        let (silentState, silent) = await run(Wave.file(Data(count: 32_000)), minimum: 10)
        XCTAssertTrue(silent?.failure?.contains("completely silent") == true)
        XCTAssertEqual(silentState, .failed(silent?.failure ?? ""))
        XCTAssertTrue(silent?.steps.first?.text.contains("Test Mic") == true)
        XCTAssertEqual(silent?.steps.last?.kind, .failed)
        let loud = Data((0..<16_000).flatMap { _ in [UInt8(0x00), UInt8(0x40)] })
        let (_, heard) = await run(Wave.file(loud), minimum: 10)
        XCTAssertTrue(heard?.failure?.contains("loudest level -6 dB") == true)
        let (_, short) = await run(Wave.file(Data(count: 3_200)), minimum: 8_000)
        XCTAssertEqual(short?.failure, "The recording was too short: 0.10 s. At least 0.25 s is needed, so nothing was sent.")
    }

    func testPartialTextsAreThinned() {
        let trace = TraceRecorder(progress: DictationProgress(id: UUID(), started: Date(), live: true, speechModel: "m"), onProgress: { _ in })
        for index in 0..<500 { trace.add(.hearing, "word \(index)") }
        XCTAssertEqual(trace.steps.count, 1)
        trace.add(.transcript, "all")
        XCTAssertEqual(trace.steps.map(\.kind), [.hearing, .transcript])
    }

    @MainActor
    func testMonitorKeepsTheRunningDictation() async throws {
        let monitor = DictationMonitor()
        var first = DictationProgress(id: UUID(), started: Date(), live: true, speechModel: "a")
        let second = DictationProgress(id: UUID(), started: Date(), live: true, speechModel: "b")
        monitor.receive(first)
        monitor.receive(second)
        first.phase = .finished
        monitor.receive(first)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(monitor.progress, second)
    }

    func testCancelledJobClosesTheConnectionWithoutUploading() async throws {
        let socket = FakeSocket { $0.contains("setup") ? [self.ready] : [] }
        let job = VoiceDictationJob(preset: gemini, backend: BatchBackend(), recorder: StreamRecorder(),
                                    live: session(gemini, socket), minimumBytes: 10, playsSounds: false)
        job.begin(authorized: true)
        try await Task.sleep(nanoseconds: 100_000_000)
        job.cancel()
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertGreaterThan(socket.closed, 0)
        XCTAssertFalse(socket.sent.contains { $0.contains("activityEnd") })
        XCTAssertNil(job.result)
    }

    func testElevenLabsRecordingCarriesDictionaryAndFormatting() throws {
        func body(_ model: String, smart: Bool = true) throws -> String {
            let preset = DictationPreset(speechProvider: .elevenLabs, speechModel: model,
                                         dictionary: ["Vibe Key", "one two three four five six", "a<b"], smartFormatting: smart)
            let request = try ElevenLabsBatch.request(Data("WAV".utf8), preset: preset, key: "secret", boundary: "B")
            XCTAssertEqual(request.value(forHTTPHeaderField: "xi-api-key"), "secret")
            return String(decoding: request.httpBody!, as: UTF8.self)
        }
        let smart = try body("scribe_v3")
        XCTAssertTrue(smart.contains("name=\"model_id\"\r\n\r\nscribe_v3\r\n"))
        XCTAssertTrue(smart.contains("name=\"no_verbatim\"\r\n\r\ntrue\r\n"))
        XCTAssertTrue(smart.contains("name=\"tag_audio_events\"\r\n\r\nfalse\r\n"))
        XCTAssertEqual(smart.components(separatedBy: "name=\"keyterms\"").count - 1, 1)
        XCTAssertTrue(smart.contains("Vibe Key"))
        XCTAssertTrue(smart.hasSuffix("WAV\r\n--B--\r\n"))
        XCTAssertTrue(try body("scribe_v3", smart: false).contains("name=\"no_verbatim\"\r\n\r\nfalse\r\n"))
        XCTAssertFalse(try body("scribe_v1").contains("no_verbatim"))
        XCTAssertFalse(try body("scribe_v1").contains("keyterms"))
        let one = DictationPreset(speechProvider: .elevenLabs, speechModel: "scribe_v2", languages: ["uk"])
        let request = try ElevenLabsBatch.request(Data(), preset: one, key: "k", boundary: "B")
        XCTAssertTrue(String(decoding: request.httpBody!, as: UTF8.self).contains("name=\"language_code\"\r\n\r\nuk\r\n"))
        var two = one
        two.languages = ["en", "uk"]
        XCTAssertFalse(String(decoding: try ElevenLabsBatch.request(Data(), preset: two, key: "k", boundary: "B").httpBody!, as: UTF8.self).contains("language_code"))
        XCTAssertTrue(try ElevenLabsLive(one).request(key: "k", endpoint: nil).url!.query!.contains("language_code=uk"))
    }

    func testMicrophoneAudioBecomes16kHzMono() throws {
        let source = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let target = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true))
        let converter = try XCTUnwrap(AVAudioConverter(from: source, to: target))
        var total = 0, peak: Int16 = 0
        for block in 0..<50 {
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 4_800))
            buffer.frameLength = 4_800
            for channel in 0..<2 {
                for frame in 0..<4_800 {
                    buffer.floatChannelData![channel][frame] = 0.5 * sin(Float(block * 4_800 + frame) * 2 * .pi * 440 / 48_000)
                }
            }
            let data = MicrophoneStreamer.convert(buffer, converter, target) ?? Data()
            total += data.count
            data.withUnsafeBytes { for sample in $0.bindMemory(to: Int16.self) { peak = max(peak, sample) } }
        }
        XCTAssertEqual(Double(total) / 32_000, 5, accuracy: 0.05)
        XCTAssertEqual(Double(peak) / 32_767, 0.5, accuracy: 0.1)
    }

    func testWaveFileIsReadable() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        try Wave.file(Data(count: 32_000)).write(to: url)
        let file = try AVAudioFile(forReading: url)
        XCTAssertEqual(file.fileFormat.sampleRate, 16_000)
        XCTAssertEqual(file.fileFormat.channelCount, 1)
        XCTAssertEqual(file.length, 16_000)
    }

    func testHearingWarnsAndRecovers() {
        var progress = DictationProgress(id: UUID(), started: Date(), live: true, speechModel: "m")
        let start = Date()
        func hear(_ level: Float, _ seconds: Double) { progress.hear(level, at: start.addingTimeInterval(seconds)) }
        hear(-120, 0)
        hear(-120, 1.9)
        XCTAssertEqual(progress.hearing, .sound)
        hear(-120, 2)
        XCTAssertEqual(progress.hearing, .nothing)
        hear(-60, 2.1)
        XCTAssertEqual(progress.hearing, .quiet)
        hear(-20, 2.2)
        XCTAssertEqual(progress.hearing, .sound)
        // A pause after speech is quiet, not a dead microphone.
        hear(-120, 4.3)
        XCTAssertEqual(progress.hearing, .quiet)
        for index in 0..<300 { hear(-30, 5 + Double(index)) }
        XCTAssertEqual(progress.levels.count, 100)
        XCTAssertEqual(progress.history.count, 306)
        // Only a voice marks the listening lane, at most every tenth of a second.
        XCTAssertFalse(progress.signals.isEmpty)
        XCTAssertTrue(progress.signals.allSatisfy { $0.kind == .record })
        XCTAssertEqual(MicrophoneStreamer.decibels(Data([0, 0, 0, 0])), -120)
        XCTAssertEqual(MicrophoneStreamer.decibels(Data([0x00, 0x40])), -6.02, accuracy: 0.01)
    }

    func testJobReportsLevelsWhileRecording() {
        final class Recorder: VoiceRecording {
            var source: String? { "Desk" }
            func start() throws {}
            func stop() -> Data? { Data(count: 64_000) }
            func level() -> Float? { -120 }
        }
        let job = VoiceDictationJob(preset: DictationPreset(), backend: UnifiedVoiceBackend(key: { _, _ in nil }), recorder: Recorder(), playsSounds: false)
        job.begin(authorized: true)
        let now = Date()
        job.measure(at: now)
        job.measure(at: now.addingTimeInterval(3))
        XCTAssertEqual(job.progress.microphone, "Desk")
        XCTAssertEqual(job.progress.levels, [-120, -120])
        XCTAssertEqual(job.progress.hearing, .nothing)
        job.cancel()
        job.measure(at: now.addingTimeInterval(4))
        XCTAssertEqual(job.progress.levels.count, 2)
    }

    func testMonitorCancelsTheRunningDictationAtOnce() {
        final class Recorder: VoiceRecording {
            func start() throws {}
            func stop() -> Data? { Data(count: 64_000) }
        }
        let monitor = DictationMonitor()
        let job = VoiceDictationJob(preset: DictationPreset(), backend: UnifiedVoiceBackend(key: { _, _ in nil }), recorder: Recorder(), playsSounds: false)
        job.begin(authorized: true)
        monitor.track(job)
        XCTAssertTrue(monitor.cancelRunning())
        XCTAssertEqual(job.progress.phase, .cancelled)
        XCTAssertFalse(monitor.cancelRunning())
    }

    @MainActor
    func testHistoryKeepsAudioAndTranscribesItAgain() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let suite = "audio-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let history = DictationHistory(url: folder.appendingPathComponent("h.json"), defaults: defaults)
        let audio = Wave.file(Data(repeating: 0x20, count: 64_000))
        var failed = DictationResult(raw: "", text: "", preset: DictationPreset(), failure: "offline")
        failed.audio = audio
        failed.microphone = "M4"
        history.add(failed)
        XCTAssertEqual(history.records[0].microphone, "M4")
        XCTAssertEqual(history.audio(failed.id), audio)
        let path = try XCTUnwrap(history.audioURL(failed.id)).path
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int, 0o600)

        final class Box: @unchecked Sendable { var result: DictationResult? }
        struct Backend: VoiceBackend {
            func transcribe(_ audio: Data, preset: DictationPreset) async throws -> String { "bytes \(audio.count)" }
            func rewrite(_ text: String, preset: DictationPreset, onPartial: @escaping @Sendable (String) -> Void) async throws -> RewriteResult {
                RewriteResult(text: text)
            }
        }
        let box = Box()
        let done = expectation(description: "again")
        VoiceDictation.run(audio, id: failed.id, preset: DictationPreset(), backend: Backend(), observer: DictationObserver(onResult: {
            box.result = $0
            done.fulfill()
        }))
        await fulfillment(of: [done], timeout: 5)
        history.replace(try XCTUnwrap(box.result))
        XCTAssertEqual(history.records.count, 1)
        XCTAssertNil(history.records[0].failure)
        XCTAssertEqual(history.records[0].text, "bytes \(audio.count)")
        XCTAssertNil(history.records[0].original)
        // Transcribing the kept recording again keeps the microphone it came from.
        XCTAssertEqual(history.records[0].microphone, "M4")

        // A failed second attempt keeps the text.
        history.replace(failed)
        XCTAssertEqual(history.records[0].text, "bytes \(audio.count)")
        XCTAssertTrue(history.records[0].warning?.contains("offline") == true)

        // A new version is a second transcript above the first, with its own copy of the recording.
        let version = DictationResult(raw: "v2", text: "v2", preset: DictationPreset())
        history.addVersion(version, of: failed.id, audio: audio)
        XCTAssertEqual(history.records.map(\.id), [version.id, failed.id])
        XCTAssertEqual(history.records[0].versionOf, failed.id)
        XCTAssertEqual(history.records[0].microphone, "M4")
        XCTAssertEqual(history.records[1].text, "bytes \(audio.count)")
        XCTAssertEqual(history.audio(version.id), audio)
        history.remove(version.id)

        history.trimAudio(to: 10)
        XCTAssertFalse(history.hasAudio(failed.id))
        history.keepsAudio = false
        var second = DictationResult(raw: "a", text: "a", preset: DictationPreset())
        second.audio = audio
        history.add(second)
        XCTAssertFalse(history.hasAudio(second.id))
        history.keepsAudio = true
        var third = DictationResult(raw: "a", text: "a", preset: DictationPreset())
        third.audio = audio
        history.add(third)
        XCTAssertTrue(history.hasAudio(third.id))
        history.remove(third.id)
        XCTAssertFalse(history.hasAudio(third.id))
        XCTAssertEqual(RecordedAudio.peaks(audio, count: 4).count, 4)
        XCTAssertEqual(RecordedAudio.seconds(audio), 2)
    }
}
