import AppKit
import AVFoundation
import Foundation
import MolanziCore

protocol VoiceRecording: AnyObject {
    func start() throws
    /// Returns the WAV data and deletes the temporary file.
    func stop() -> Data?
    /// Called with each piece of 16 kHz mono PCM; recorders that only write a file ignore it.
    var onAudio: ((Data) -> Void)? { get set }
    /// The microphone in use, when known.
    var source: String? { get }
    /// Called when the recording cannot use the chosen microphone.
    var onNote: ((String) -> Void)? { get set }
    /// The peak in decibels since the last call; nil when the recorder does not measure.
    func level() -> Float?
}

extension VoiceRecording {
    var onAudio: ((Data) -> Void)? { get { nil } set {} }
    var source: String? { nil }
    var onNote: ((String) -> Void)? { get { nil } set {} }
    func level() -> Float? { nil }
}

final class MicrophoneRecorder: VoiceRecording {
    private var recorder: AVAudioRecorder?
    var source: String? { AVCaptureDevice.default(for: .audio)?.localizedName }
    private let url = FileManager.default.temporaryDirectory.appendingPathComponent("molanzi-\(UUID().uuidString).wav")

    func start() throws {
        // Created readable by this user only before any audio is written.
        FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let recorder = try AVAudioRecorder(url: url, settings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16_000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
        ])
        recorder.isMeteringEnabled = true
        guard recorder.record(forDuration: 300) else {
            try? FileManager.default.removeItem(at: url)
            throw VoiceError.recordingFailed
        }
        self.recorder = recorder
    }

    func level() -> Float? {
        guard let recorder else { return nil }
        recorder.updateMeters()
        return recorder.peakPower(forChannel: 0)
    }

    func stop() -> Data? {
        recorder?.stop()
        recorder = nil
        defer { try? FileManager.default.removeItem(at: url) }
        return try? Data(contentsOf: url)
    }
}

public struct DictationResult: Equatable, Sendable {
    public var id: UUID
    public var raw: String
    public var text: String
    public var warning: String?
    public var audioSeconds: Double
    public var speechSeconds: Double
    /// nil when cleanup is off or had nothing to do.
    public var cleanupSeconds: Double?
    public var preset: DictationPreset
    public var steps: [DictationStep]
    /// Why there is no text.
    public var failure: String?
    /// The recording as a WAV file.
    public var audio: Data?

    public init(id: UUID = UUID(), raw: String, text: String, warning: String? = nil, audioSeconds: Double = 0, speechSeconds: Double = 0,
                cleanupSeconds: Double? = nil, preset: DictationPreset, steps: [DictationStep] = [], failure: String? = nil) {
        self.id = id
        self.raw = raw
        self.text = text
        self.warning = warning
        self.audioSeconds = audioSeconds
        self.speechSeconds = speechSeconds
        self.cleanupSeconds = cleanupSeconds
        self.preset = preset
        self.steps = steps
        self.failure = failure
    }
}

/// Everything a running dictation reports. Called on any thread.
public struct DictationObserver: Sendable {
    public var onProgress: @Sendable (DictationProgress) -> Void
    /// Called once per dictation that sent audio, also when it failed.
    public var onResult: @Sendable (DictationResult) -> Void
    /// A step that follows the result.
    public var onStep: @Sendable (UUID, DictationStep) -> Void

    public init(onProgress: @escaping @Sendable (DictationProgress) -> Void = { _ in },
                onResult: @escaping @Sendable (DictationResult) -> Void = { _ in },
                onStep: @escaping @Sendable (UUID, DictationStep) -> Void = { _, _ in }) {
        self.onProgress = onProgress
        self.onResult = onResult
        self.onStep = onStep
    }
}

public protocol VoiceJob: DictationJob {
    var result: DictationResult? { get }
    var progress: DictationProgress { get }
}

/// A lock guards the state: recording runs on the main thread, requests in a task, and the device thread only polls.
final class VoiceDictationJob: VoiceJob, @unchecked Sendable {
    private let lock = NSLock()
    private var value = DictationState.recording
    private var resultValue: DictationResult?
    private var stopRequested = false
    private var recordingStarted = false
    private var task: Task<Void, Never>?
    private var meter: Timer?
    private let preset: DictationPreset
    private let backend: VoiceBackend
    private let recorder: VoiceRecording
    private let live: LiveTranscribing?
    private let minimumBytes: Int
    private let playsSounds: Bool
    private let observer: DictationObserver
    private let trace: TraceRecorder
    private let id: UUID
    private let early: EarlyCorrection?
    private let screen: ScreenReading?
    private var recorded: Data?

    var state: DictationState { lock.lock(); defer { lock.unlock() }; return value }
    var result: DictationResult? { lock.lock(); defer { lock.unlock() }; return resultValue }
    var progress: DictationProgress { trace.progress }
    var warning: String? { result?.warning }

    init(id: UUID = UUID(), preset: DictationPreset, backend: VoiceBackend, recorder: VoiceRecording, live: LiveTranscribing? = nil, minimumBytes: Int = 16_000 * 2 / 4,
         playsSounds: Bool = true, observer: DictationObserver = DictationObserver(), early: EarlyCorrection.Timing = .init(),
         screen: ScreenSource? = nil) {
        self.id = id
        self.preset = preset
        self.backend = backend
        self.recorder = recorder
        self.live = live
        self.minimumBytes = minimumBytes
        self.playsSounds = playsSounds
        self.observer = observer
        var progress = DictationProgress(id: id, started: Date(), live: live != nil, speechModel: preset.speechModel,
                                         textModel: preset.textProvider == nil ? nil : preset.textModel)
        if preset.textProvider != nil { progress.translation = preset.translateTo.map(SpokenLanguages.name) }
        let reading = preset.usesScreenContext ? screen.map(ScreenReading.init) : nil
        progress.screen = reading != nil
        self.screen = reading
        trace = TraceRecorder(progress: progress, onProgress: observer.onProgress)
        self.early = live != nil && preset.textProvider != nil && preset.correctsEarly
            ? EarlyCorrection(preset: preset, backend: backend, trace: trace, timing: early, screen: reading) : nil
    }

    func begin(authorized: Bool) {
        lock.lock()
        let stopped = stopRequested
        lock.unlock()
        // Released while waiting for permission: do not record.
        guard !stopped else {
            stopEarly(VoiceError.provider("Dictation was stopped before recording started."))
            return
        }
        guard authorized else { stopEarly(VoiceError.microphoneDenied); return }
        // Read while the user speaks; recording never waits for it.
        screen?.start(preset: preset, backend: backend, trace: trace)
        trace.add(.recording, [preset.speechModel, recorder.source.map { "microphone: " + $0 }].compactMap { $0 }.joined(separator: " · "))
        trace.update { [recorder] in $0.microphone = recorder.source }
        recorder.onNote = { [trace] note in trace.add(.microphone, note) }
        observer.onProgress(trace.progress)
        do {
            if let live {
                live.onUpdate = { [trace, early] update in
                    switch update {
                    case .connected:
                        trace.add(.connected)
                        trace.update { $0.begin(.transcribe, Date()) }
                    case .heard(let text, let interim):
                        let heard = [text, interim].filter { !$0.isEmpty }.joined(separator: " ")
                        trace.add(.hearing, heard)
                        trace.update { $0.transcript = text; $0.interim = interim }
                        early?.hear(heard)
                    }
                }
                recorder.onAudio = { live.send($0) }
                live.start()
            }
            try recorder.start()
            startMeter()
            lock.lock()
            recordingStarted = true
            let alreadyStopped = stopRequested
            lock.unlock()
            // Released while the recorder was starting: stop it here.
            if alreadyStopped { stopAndProcess(); return }
            if playsSounds { NSSound(named: "Tink")?.play() }
        } catch {
            live?.cancel()
            stopEarly(error)
        }
    }

    private func startMeter() {
        meter = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] timer in
            guard let self, self.state == .recording else { timer.invalidate(); return }
            self.measure(at: Date())
        }
    }

    func measure(at now: Date) {
        guard let level = recorder.level() else { return }
        trace.update { $0.hear(level, at: now) }
    }

    private func stopEarly(_ error: Error) {
        screen?.cancel()
        let reason = error.localizedDescription
        set(.failed(reason))
        trace.add(.failed, ProviderMessage.details(error))
        trace.update { $0.phase = .failed(reason) }
        report(reason, audioSeconds: 0)
    }

    func finish() {
        lock.lock()
        guard !stopRequested else { lock.unlock(); return }
        stopRequested = true
        let started = recordingStarted
        lock.unlock()
        guard started else { return }
        stopAndProcess()
    }

    private func stopAndProcess() {
        set(.processing)
        trace.add(.released)
        trace.update { $0.phase = .transcribing }
        early?.release()
        // Streaming audio arrives in small buffers; wait for the one that holds the last word.
        DispatchQueue.main.asyncAfter(deadline: .now() + (live == nil ? 0 : 0.15)) { [self] in
            let audio = recorder.stop()
            if playsSounds { NSSound(named: "Pop")?.play() }
            process(audio)
        }
    }

    func cancel() {
        lock.lock()
        stopRequested = true
        let running = task
        lock.unlock()
        running?.cancel()
        early?.cancel()
        screen?.cancel()
        live?.cancel()
        set(.failed("Cancelled"))
        trace.update { $0.phase = .cancelled }
        DispatchQueue.main.async { [self] in _ = recorder.stop() }
    }

    private func process(_ audio: Data?) {
        // An accidental tap is not uploaded.
        guard let audio, audio.count >= minimumBytes else {
            live?.cancel()
            early?.cancel()
            screen?.cancel()
            let length = Double(max(0, (audio?.count ?? 0) - 44)) / 32_000
            let reason = String(format: "The recording was too short: %.2f s. At least %.2f s is needed, so nothing was sent.",
                                length, Double(minimumBytes) / 32_000)
            set(.failed(reason))
            trace.add(.failed, reason)
            trace.update { $0.phase = .failed(reason) }
            report(reason, audioSeconds: length)
            return
        }
        let seconds = Double(audio.count) / 32_000
        recorded = audio
        let work = Task { [self] in
            do {
                let started = Date()
                trace.add(.sentAudio, UnifiedVoiceBackend.speechSummary(preset) + String(format: " · %.1f s of audio", seconds) + " · " + Wave.level(audio))
                let (spoken, problem) = try await recognize(audio)
                let raw = spoken.trimmingCharacters(in: .whitespacesAndNewlines)
                trace.add(.transcript, raw)
                trace.update { $0.transcript = raw; $0.interim = "" }
                var result = DictationResult(id: id, raw: raw, text: raw, warning: problem, audioSeconds: seconds,
                                             speechSeconds: Date().timeIntervalSince(started), preset: preset)
                if raw.isEmpty {
                    early?.cancel()
                    screen?.cancel()
                    trace.update { $0.correction = "" }
                    let reason = String(format: "No speech was recognized by %@ in %.1f s of audio. ", preset.speechModel, seconds)
                        + Wave.level(audio, explained: true)
                    trace.add(.failed, reason)
                    result.failure = reason
                }
                else if preset.textProvider != nil { await correct(&result) }
                deliver(result)
            } catch { fail(error, audioSeconds: seconds) }
        }
        lock.lock()
        task = work
        let stopped = value
        lock.unlock()
        if case .failed = stopped { work.cancel(); live?.cancel() }
    }

    private func correct(_ result: inout DictationResult) async {
        let started = Date()
        var preset = preset
        let context = await screen?.value()
        context?.apply(to: &preset)
        if let draft = early?.take(result.raw, screen: context) {
            trace.update { $0.phase = .correcting }
            if let edited = try? await draft.task.value {
                let text = edited.text.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty { result.text = text }
                trace.insert(draft.steps)
                result.cleanupSeconds = Date().timeIntervalSince(started)
                return
            }
            // Cancelled together with the dictation; otherwise the text is sent again.
            if Task.isCancelled { return }
            trace.update { $0.drop(.correct, Date()); $0.begin(.correct, Date()) }
        }
        trace.add(.sentInstructions, UnifiedVoiceBackend.cleanupInstructions(preset))
        trace.add(.sentText, preset.textProvider == .local ? LocalCleanup.prompt(result.raw) : result.raw)
        trace.update { $0.phase = .correcting }
        do {
            let edited = try await backend.rewrite(result.raw, preset: preset) { [trace] text in
                trace.add(.correcting, text)
                trace.update { $0.correction = text }
            }
            let text = edited.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { result.text = text }
            trace.add(.corrected, result.text)
            trace.update { $0.correction = text }
            if let usage = edited.usage { trace.add(.usage, usage) }
        } catch {
            // A failed cleanup must not lose the recognized words.
            let failure = "Text cleanup failed, so the original transcript was used: " + ProviderMessage.describe(error)
            result.warning = [result.warning, failure].compactMap { $0 }.joined(separator: " ")
            trace.add(.failed, "Text cleanup failed, so the original transcript was used. " + ProviderMessage.details(error))
            trace.update { $0.correction = "" }
        }
        result.cleanupSeconds = Date().timeIntervalSince(started)
    }

    private func fail(_ error: Error, audioSeconds: Double) {
        early?.cancel()
        screen?.cancel()
        let reason = ProviderMessage.describe(error)
        lock.lock()
        guard value == .processing else { lock.unlock(); return }
        value = .failed(reason)
        lock.unlock()
        trace.add(.failed, ProviderMessage.details(error))
        trace.update { $0.phase = .failed(reason) }
        report(reason, audioSeconds: audioSeconds)
    }

    private func report(_ reason: String, audioSeconds: Double) {
        var result = DictationResult(id: id, raw: "", text: "", audioSeconds: audioSeconds, preset: preset,
                                     steps: trace.steps, failure: reason)
        result.audio = recorded
        observer.onResult(result)
    }

    /// How the text reached the user; known only after the result.
    func delivered(_ note: String) {
        if let step = trace.add(.delivered, note) { observer.onStep(id, step) }
    }

    /// A failed live connection must not lose what was said: the kept recording is sent instead.
    private func recognize(_ audio: Data) async throws -> (String, String?) {
        let onPartial: @Sendable (String) -> Void = { [trace] text in
            trace.add(.hearing, text)
            trace.update { $0.transcript = ""; $0.interim = text }
        }
        guard let live else { return (try await backend.transcribe(audio, preset: preset, onPartial: onPartial), nil) }
        do { return (try await live.finish(), nil) } catch {
            try Task.checkCancellation()
            trace.add(.fallback, ProviderMessage.details(error))
            let text = try await backend.transcribe(audio, preset: preset, onPartial: onPartial)
            return (text, "Live transcription failed, so the finished recording was used instead: " + ProviderMessage.describe(error))
        }
    }

    /// Nothing is delivered after a cancellation.
    private func deliver(_ result: DictationResult) {
        lock.lock()
        guard value == .processing else { lock.unlock(); return }
        var result = result
        result.steps = trace.steps
        result.audio = recorded
        resultValue = result
        // The history must know the result before anyone can report its delivery.
        observer.onResult(result)
        value = result.failure.map { .failed($0) } ?? .finished(result.text)
        lock.unlock()
        trace.update { $0.phase = result.failure.map { .failed($0) } ?? .finished }
    }

    private func set(_ state: DictationState) {
        lock.lock(); defer { lock.unlock() }
        switch value {
        case .finished, .failed: return
        case .recording, .processing: value = state
        }
    }
}

public enum VoiceDictation {
    /// The system asks for the microphone on first use.
    public static func start(_ preset: DictationPreset, observer: DictationObserver = DictationObserver()) -> VoiceJob {
        let preset = SpokenLanguages.apply(preset)
        let backend = UnifiedVoiceBackend()
        var live: LiveTranscribing? = LiveDialects.make(preset).map { dialect in
            // The Keychain is read by the session's own task, never on the caller's thread.
            LiveSession(dialect: dialect) { try backend.requireKey(preset.speechProvider, preset) }
        }
        if preset.speechProvider == .local {
            if LocalModels.find(preset.speechModel)?.streaming == true {
                live = LocalLiveSession { try LocalModels.path(preset.speechModel) }
            } else {
                live = LocalRepeatSession(prepare: { try await LocalEngine.shared.load(preset.speechModel) },
                                          transcribe: { try await LocalEngine.shared.transcribe(Wave.file($0), preset: preset) })
            }
        }
        if preset.textProvider == .local { LocalCleanup.prepare(preset.textModel) }
        // Only the engine can record from a chosen microphone; the file recorder always uses the system default.
        let recorder: VoiceRecording = live == nil && preset.microphone == nil ? MicrophoneRecorder() : MicrophoneStreamer(microphone: preset.microphone)
        let job = VoiceDictationJob(preset: preset, backend: backend, recorder: recorder, live: live, observer: observer,
                                    screen: preset.usesScreenContext ? .system : nil)
        AVCaptureDevice.requestAccess(for: .audio) { granted in
            DispatchQueue.main.async { job.begin(authorized: granted) }
        }
        return job
    }
}

/// A kept recording in place of a microphone.
final class SavedRecording: VoiceRecording {
    let audio: Data
    var source: String? { "saved recording" }
    init(_ audio: Data) { self.audio = audio }
    func start() throws {}
    func stop() -> Data? { audio }
}

extension VoiceDictation {
    /// Transcribes a kept recording; nothing is pasted or copied.
    public static func transcribeAgain(_ audio: Data, id: UUID, preset: DictationPreset, observer: DictationObserver) {
        run(audio, id: id, preset: SpokenLanguages.apply(preset), backend: UnifiedVoiceBackend(), observer: observer)
    }

    static func run(_ audio: Data, id: UUID, preset: DictationPreset, backend: VoiceBackend, observer: DictationObserver) {
        let job = VoiceDictationJob(id: id, preset: preset, backend: backend, recorder: SavedRecording(audio), playsSounds: false, observer: observer)
        job.begin(authorized: true)
        job.finish()
    }
}

public enum RecordedAudio {
    public static func seconds(_ file: Data) -> Double { Double(((try? Wave.samples(file)) ?? []).count) / 16_000 }

    /// The peak of each of count equal parts, 0 to 1.
    public static func peaks(_ file: Data, count: Int) -> [Float] {
        guard let samples = try? Wave.samples(file), !samples.isEmpty, count > 0 else { return [] }
        return (0..<count).map { part in
            let start = samples.count * part / count, end = max(start + 1, samples.count * (part + 1) / count)
            return samples[start..<min(end, samples.count)].reduce(Float(0)) { max($0, abs($1)) }
        }
    }
}
