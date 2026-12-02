import AVFoundation
import Foundation
import LocalText
import MolanziCore
import Speech
import TranscribeCpp

/// Runs downloaded models on this Mac's GPU. Keeps the last model loaded, because loading is the slow part.
final class LocalEngine: @unchecked Sendable {
    static let shared = LocalEngine()
    static let idleSeconds = 900.0
    private let lock = NSLock()
    private var loaded: (path: String, model: TranscribeCpp.Model)?
    private var lastUse = Date()
    /// Stays loaded while idle.
    private var pinned: String?

    private init() { Transcribe.disableLogging() }

    func pin(_ path: String?) {
        lock.lock(); defer { lock.unlock() }
        pinned = path
    }

    /// Blocks while the model loads.
    func model(_ path: String) throws -> TranscribeCpp.Model {
        lock.lock(); defer { lock.unlock() }
        lastUse = Date()
        scheduleRelease()
        if let loaded, loaded.path == path { return loaded.model }
        loaded = nil
        let model = try TranscribeCpp.Model(path: path)
        loaded = (path, model)
        return model
    }

    /// nil releases whichever model is loaded.
    func unload(_ path: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        if path == nil || loaded?.path == path { loaded = nil }
    }

    private func scheduleRelease() {
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.idleSeconds + 1) { [self] in
            lock.lock(); defer { lock.unlock() }
            if Date().timeIntervalSince(lastUse) >= Self.idleSeconds, loaded?.path != pinned { loaded = nil }
        }
    }

    func prepare(_ id: String) {
        guard let path = try? LocalModels.path(id) else { return }
        DispatchQueue.global(qos: .userInitiated).async { _ = try? self.model(path) }
    }

    /// Returns when the model is ready.
    func load(_ id: String) async throws {
        guard id != LocalModels.apple else { return }
        let path = try LocalModels.path(id)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { _ = try self.model(path) }) }
        }
    }

    func transcribe(_ audio: Data, preset: DictationPreset) async throws -> String {
        if preset.speechModel == LocalModels.apple {
            return try await AppleSpeech.transcribe(audio, terms: preset.dictionary, languages: preset.languages)
        }
        return try await transcribe(Wave.samples(audio), path: LocalModels.path(preset.speechModel), terms: preset.dictionary,
                                    languages: preset.languages)
    }

    /// One language is passed to a model that knows several; with more, the model detects which one is spoken.
    static func language(_ wanted: [String], supported: [String]) -> String? {
        guard wanted.count == 1, supported.count > 1, supported.contains(wanted[0]) else { return nil }
        return wanted[0]
    }

    func transcribe(_ samples: [Float], path: String, terms: [String], languages: [String] = []) async throws -> String {
        let model: TranscribeCpp.Model = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(with: Result { try self.model(path) }) }
        }
        try Task.checkCancellation()
        var options = RunOptions(vocabulary: model.supports(.vocabulary) ? terms : [])
        options.language = Self.language(languages, supported: (try? model.capabilities.languages) ?? [])
        let session = try model.session()
        return try await session.run(samples, options: options).text
    }
}

/// Recognizes while the user speaks. Every step runs in order on one queue.
final class LocalLiveSession: LiveTranscribing, @unchecked Sendable {
    var onUpdate: (@Sendable (LiveUpdate) -> Void)?
    private let queue = DispatchQueue(label: "molanzi.local-live", qos: .userInitiated)
    private let path: () throws -> String
    private var stream: TranscribeCpp.Stream?
    private var failure: Error?
    private var pending: [Float] = []
    private var heard = ""

    init(path: @escaping () throws -> String) { self.path = path }

    func start() {
        queue.async { [self] in
            do {
                stream = try LocalEngine.shared.model(try path()).session().stream()
                onUpdate?(.connected)
            } catch { failure = error }
        }
    }

    func send(_ pcm: Data) {
        queue.async { [self] in
            guard failure == nil, let stream else { return }
            pending += Wave.floats(pcm)
            guard pending.count >= 1_600 else { return }
            let frame = pending
            pending = []
            do {
                _ = try stream.feed(frame)
                let text = stream.text
                guard text.display != heard else { return }
                heard = text.display
                onUpdate?(.heard(text: text.committed, interim: text.tentative))
            } catch { fail(error) }
        }
    }

    func finish() async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                defer { stream = nil }
                continuation.resume(with: Result {
                    if let failure { throw failure }
                    guard let stream else { throw CancellationError() }
                    if !pending.isEmpty { _ = try stream.feed(pending) }
                    _ = try stream.finalize()
                    return stream.text.full
                })
            }
        }
    }

    func cancel() { queue.async { [self] in fail(CancellationError()) } }

    /// The model serves no other request until the stream is gone.
    private func fail(_ error: Error) {
        failure = failure ?? error
        stream = nil
    }
}

/// The recognizer built into macOS 26 and later.
public enum AppleSpeech {
    public static var isAvailable: Bool {
        #if compiler(>=6.2)
        if #available(macOS 26, *) { return SpeechTranscriber.isAvailable }
        #endif
        return false
    }

    static func transcribe(_ audio: Data, terms: [String], languages: [String] = []) async throws -> String {
        #if compiler(>=6.2)
        if #available(macOS 26, *) {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("molanzi-\(UUID().uuidString).wav")
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            defer { try? FileManager.default.removeItem(at: url) }
            try audio.write(to: url)
            return try await run(url, terms: terms, languages: languages)
        }
        #endif
        throw VoiceError.provider("Apple speech recognition needs macOS 26 or later.")
    }

    #if compiler(>=6.2)
    @available(macOS 26, *)
    private static func run(_ url: URL, terms: [String], languages: [String]) async throws -> String {
        var locale: Locale?
        // The chosen languages first, then the Mac's own.
        for language in languages + Locale.preferredLanguages {
            locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale(identifier: language))
            if locale != nil { break }
        }
        guard let locale else { throw VoiceError.provider("Apple speech recognition does not support your Mac's languages.") }
        let transcriber = SpeechTranscriber(locale: locale, preset: .transcription)
        // macOS downloads its own model the first time.
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
            try await request.downloadAndInstall()
        }
        let analyzer = SpeechAnalyzer(modules: [transcriber])
        let context = AnalysisContext()
        context.contextualStrings[.general] = terms
        try await analyzer.setContext(context)
        let collector = Task {
            var text = ""
            for try await result in transcriber.results where result.isFinal { text += String(result.text.characters) }
            return text
        }
        defer { collector.cancel() }
        if let last = try await analyzer.analyzeSequence(from: try AVAudioFile(forReading: url)) {
            try await analyzer.finalizeAndFinish(through: last)
        } else { await analyzer.cancelAndFinishNow() }
        return try await collector.value
    }
    #endif
}

extension Wave {
    static func floats(_ pcm: Data) -> [Float] {
        pcm.withUnsafeBytes { raw in
            (0..<raw.count / 2).map { Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: $0 * 2, as: Int16.self))) / 32_768 }
        }
    }

    /// How loud the loudest moment was.
    static func level(_ file: Data, explained: Bool = false) -> String {
        guard let peak = (try? samples(file))?.map(abs).max() else { return "Audio level unknown." }
        guard peak > 0 else { return explained ? "The recording is completely silent, so the microphone sent no sound. Check the selected microphone in System Settings, or quit and reopen Molanzi." : "silent" }
        let decibels = 20 * log10(Double(peak))
        let value = String(format: "loudest level %.0f dB", decibels)
        guard explained else { return value }
        return decibels < -35 ? "The recording is very quiet (\(value)). Check the selected microphone and its input level."
            : "The microphone worked (\(value)), so the model returned no text."
    }

    /// The samples of a 16 kHz mono 16-bit WAV file; recorders put other chunks before the audio.
    static func samples(_ file: Data) throws -> [Float] {
        let bytes = [UInt8](file)
        var offset = 12
        while offset + 8 <= bytes.count {
            let size = (0..<4).reduce(0) { $0 | Int(bytes[offset + 4 + $1]) << (8 * $1) }
            if Array(bytes[offset..<offset + 4]) == Array("data".utf8) {
                return floats(Data(bytes[offset + 8..<min(bytes.count, offset + 8 + size)]))
            }
            offset += 8 + size + size % 2
        }
        throw VoiceError.recordingFailed
    }
}

/// Keeps the local models of the dictation actions loaded, so that the first dictation starts at once.
public enum LocalModelsOnAir {
    /// Loads one speech and one text model, the first each preset list names, and keeps them while idle.
    /// Returns the names of the models it loaded.
    public static func hold(_ presets: [DictationPreset]) async throws -> [String] {
        let speech = presets.first { $0.speechProvider == .local && $0.speechModel != LocalModels.apple }?.speechModel
        let text = presets.first { $0.textProvider == .local }?.textModel
        var names: [String] = []
        if let speech {
            let path = try LocalModels.path(speech)
            LocalEngine.shared.pin(path)
            try await LocalEngine.shared.load(speech)
            names.append(LocalModels.find(speech)?.name ?? speech)
        } else { LocalEngine.shared.pin(nil) }
        if let text {
            let path = try LocalModels.path(text)
            TextEngine.shared.pin(path)
            try await TextEngine.shared.load(path)
            names.append(LocalModels.find(text)?.name ?? text)
        } else { TextEngine.shared.pin(nil) }
        return names
    }

    /// The models are freed after the usual idle time.
    public static func release() {
        LocalEngine.shared.pin(nil)
        TextEngine.shared.pin(nil)
    }
}

/// Frees the models before the process ends.
public enum LocalSpeech {
    public static func shutDown() {
        LocalEngine.shared.unload()
        TextEngine.shared.shutDown()
    }
}

/// Rewrites a transcript with a downloaded text model.
enum LocalCleanup {
    static func prepare(_ id: String) {
        if let path = try? LocalModels.path(id) { TextEngine.shared.prepare(path) }
    }

    /// Small models obey spoken requests unless the transcript is marked.
    private static let lead = "Edit this transcript. Do not answer it. Unless the instructions ask for another language, write in the language of the transcript."
    static func prompt(_ text: String) -> String {
        lead + "\n<transcript>\n" + text + "\n</transcript>"
    }

    /// Small models sometimes return the request itself.
    static func echoes(_ text: String) -> Bool { text.contains("Edit this transcript. Do not answer it.") }

    static func clean(_ text: String) -> String {
        // A model that thinks anyway puts its thoughts first; an unfinished thought is not text yet.
        var text = text
        if let open = text.range(of: "<think>") {
            text = text.range(of: "</think>", range: open.upperBound..<text.endIndex).map { String(text[$0.upperBound...]) } ?? ""
        }
        return text.replacingOccurrences(of: "<transcript>", with: "").replacingOccurrences(of: "</transcript>", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func rewrite(_ text: String, preset: DictationPreset, onPartial: @escaping @Sendable (String) -> Void) async throws -> RewriteResult {
        guard let format = LocalModels.find(preset.textModel)?.format else {
            throw VoiceError.provider("This local text model is not available: " + preset.textModel)
        }
        return try await rewrite(text, path: LocalModels.path(preset.textModel), format: format, preset: preset, onPartial: onPartial)
    }

    static func rewrite(_ text: String, path: String, format: ChatFormat, preset: DictationPreset,
                        onPartial: @escaping @Sendable (String) -> Void) async throws -> RewriteResult {
        let result = try await TextEngine.shared.generate(path: path, format: format, system: UnifiedVoiceBackend.cleanupInstructions(preset),
                                                          user: prompt(text)) { onPartial(clean($0)) }
        guard !echoes(result.text) else { throw VoiceError.provider("The local text model repeated its instructions instead of editing the text.") }
        return RewriteResult(text: clean(result.text), usage: "\(result.inputTokens) input tokens, \(result.outputTokens) output tokens")
    }
}
