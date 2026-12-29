import Foundation
import MolanziCore
import TranscribeCpp

/// Turns one WAV piece of a meeting into text.
public protocol MeetingTranscribing: Sendable {
    func transcribe(_ wav: Data) async throws -> String
    /// How many pieces may be transcribed at the same time.
    var maximumConcurrency: Int { get }
}

extension MeetingTranscribing {
    public var maximumConcurrency: Int { 1 }
}

/// Which speech model a meeting can use: recordings are transcribed after the fact, so a model that only streams is
/// replaced by the model that takes whole recordings.
enum MeetingSpeech {
    /// Cloud requests that may run at once when a meeting is transcribed again.
    static let cloudConcurrency = 4

    static func batchPreset(_ preset: DictationPreset) throws -> DictationPreset {
        var preset = preset
        guard preset.speechProvider != .local else { return preset }
        let model = VoiceModelCatalog.recordingModel(preset.speechModel)
        if isStreamOnly(model) { throw MeetingError.streamingModel(preset.speechModel) }
        preset.speechModel = model
        return preset
    }

    /// A model that only takes a live stream, with no model for whole recordings to fall back on.
    static func isStreamOnly(_ id: String) -> Bool {
        let id = id.lowercased()
        return id.contains("live") || id.contains("realtime") || id.contains("streaming")
    }

    /// The model name a meeting records, with a stream-only model replaced where possible.
    static func modelName(_ preset: DictationPreset) -> String {
        (try? batchPreset(preset))?.speechModel ?? preset.speechModel
    }
}

/// Transcribes with a dictation preset, through the same code a dictation uses, local models included.
public struct PresetTranscriber: MeetingTranscribing {
    public let preset: DictationPreset

    public init(preset: DictationPreset) {
        var preset = SpokenLanguages.apply(preset)
        if preset.speechProvider != .local { preset.speechModel = VoiceModelCatalog.recordingModel(preset.speechModel) }
        self.preset = preset
    }

    public var maximumConcurrency: Int { preset.speechProvider == .local ? 1 : MeetingSpeech.cloudConcurrency }

    public func transcribe(_ wav: Data) async throws -> String {
        if preset.speechProvider == .local {
            do {
                return try await LocalEngine.shared.transcribe(wav, preset: preset)
            } catch let error as TranscribeError where error.isTruncated {
                // A model that started repeating itself or ran out of room still heard the first part.
                if let text = error.partial?.text.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { return text }
                throw error
            }
        }
        let baseURL = preset.baseURL
        return try await RecordingTranscriber.transcribe(wav, preset: preset, key: { VoiceKeychain.key(for: $0, baseURL: baseURL) })
    }
}

extension TranscribeError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .outputRepetition: return "The local speech model started repeating itself and was stopped."
        case .outputTruncated: return "The local speech model reached its output limit before the end of the audio."
        case .aborted: return "The local speech model was stopped."
        case .inputTooLong: return "The audio is too long for the local speech model."
        case .inputTooShort: return "The audio is too short for the local speech model."
        case .modelFileNotFound: return "The local speech model file is missing. Download it again in Settings."
        case .modelLoad: return "The local speech model could not be loaded. Download it again in Settings."
        case .outOfMemory: return "This Mac ran out of memory for the local speech model."
        case .busy: return "The local speech model is busy with another recording."
        case .unsupported, .unsupportedRole: return "The local speech model cannot do this."
        case .backend: return "The GPU failed while running the local speech model."
        case .versionMismatch, .badStructSize: return "The local speech engine does not match this version of Molanzi."
        case .invalidArgument, .notImplemented, .other: return "The local speech model failed."
        }
    }
}

/// Transcribes chunks and keeps the segments in spoken order.
enum MeetingTranscription {
    struct Outcome: Equatable, Sendable {
        var segments: [MeetingSegment] = []
        var failures = 0
        var lastFailure: String?
    }

    /// nil when the chunk said nothing.
    static func segment(_ chunk: MeetingChunk, _ transcriber: MeetingTranscribing) async throws -> MeetingSegment? {
        let text = try await transcriber.transcribe(Wave.file(chunk.pcm)).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : MeetingSegment(start: chunk.start, end: chunk.end, speaker: chunk.speaker, text: text)
    }

    /// The pieces of every kept channel, cut at quiet moments.
    static func chunks(_ tracks: [(MeetingAudioTrack, URL)]) async throws -> [MeetingChunk] {
        var chunks: [MeetingChunk] = []
        for (track, url) in tracks {
            try Task.checkCancellation()
            let pcm = try await Task.detached { try MeetingAudioFile.pcm(url) }.value
            chunks += MeetingQuietCutter.chunks(pcm, speaker: track.speaker, origin: track.offset, threshold: MeetingChunker.threshold(track.speaker))
        }
        return chunks
    }

    /// Transcribes the pieces, up to the transcriber's limit at once, and reports each finished piece.
    static func run(_ chunks: [MeetingChunk], _ transcriber: MeetingTranscribing,
                    progress: @MainActor @escaping (_ done: Int, _ total: Int) -> Void) async throws -> Outcome {
        var outcome = Outcome()
        let limit = max(1, transcriber.maximumConcurrency)
        await progress(0, chunks.count)
        try await withThrowingTaskGroup(of: Result<MeetingSegment?, Error>.self) { group in
            var next = 0
            var done = 0
            func start(_ group: inout ThrowingTaskGroup<Result<MeetingSegment?, Error>, Error>) {
                let chunk = chunks[next]
                next += 1
                group.addTask {
                    do { return .success(try await segment(chunk, transcriber)) } catch { return .failure(error) }
                }
            }
            while next < min(limit, chunks.count) { start(&group) }
            while let result = try await group.next() {
                try Task.checkCancellation()
                switch result {
                case .success(let segment):
                    if let segment { MeetingSegment.insert(segment, into: &outcome.segments) }
                case .failure(let error):
                    if error is CancellationError { throw error }
                    outcome.failures += 1
                    outcome.lastFailure = error.localizedDescription
                }
                done += 1
                await progress(done, chunks.count)
                if next < chunks.count { start(&group) }
            }
        }
        return outcome
    }
}

extension MeetingStore {
    /// Transcribes a meeting's kept recordings again with another preset. An earlier transcript survives a total failure.
    public func transcribeAgain(_ id: UUID, preset: DictationPreset) async throws {
        try await transcribeAgain(id, preset: preset, identifySpeakers: false)
    }

    /// Transcribes a meeting again and, when asked and the preset's provider can tell voices apart, names each voice
    /// of the other participants. Progress is in `work[id]` until it ends; `cancelWork` stops it.
    public func transcribeAgain(_ id: UUID, preset: DictationPreset, identifySpeakers: Bool) async throws {
        let batch = try MeetingSpeech.batchPreset(preset)
        if identifySpeakers {
            guard let diarizer = MeetingDiarizers.make(batch) else { throw MeetingError.speakersUnsupported }
            try await identifySpeakersAgain(id, speechModel: batch.speechModel, diarizer: diarizer)
        } else {
            try await transcribeAgain(id, speechModel: batch.speechModel, transcriber: PresetTranscriber(preset: batch))
        }
    }

    public static func canIdentifySpeakers(_ preset: DictationPreset) -> Bool {
        guard let batch = try? MeetingSpeech.batchPreset(preset) else { return false }
        return MeetingDiarizers.make(batch) != nil
    }

    func transcribeAgain(_ id: UUID, speechModel: String, transcriber: MeetingTranscribing) async throws {
        try await perform(id, .transcribing) { [weak self] in
            guard let self, let tracks = try self.keptTracks(id) else { return }
            let chunks = try await MeetingTranscription.chunks(tracks)
            let outcome = try await MeetingTranscription.run(chunks, transcriber) { [weak self] done, total in
                self?.report(id, .transcribing, done: done, total: total)
            }
            if outcome.segments.isEmpty, outcome.failures > 0 { throw MeetingError.transcriptionFailed(outcome.lastFailure ?? "") }
            try Task.checkCancellation()
            guard var current = self.meeting(id) else { return }
            // Names of single voices would cover everyone on the other side of an undivided transcript.
            if current.segments.contains(where: { $0.voice != nil }) {
                current.speakerNames = current.speakerNames.filter { $0.key == MeetingSpeaker.me.rawValue }
                current.voices = [:]
            }
            current.segments = outcome.segments
            current.speechModel = speechModel
            current.warning = outcome.failures > 0 ? MeetingError.transcriptionFailed(outcome.lastFailure ?? "").localizedDescription : nil
            self.save(current)
        }
    }

    func identifySpeakersAgain(_ id: UUID, speechModel: String, diarizer: MeetingDiarizing) async throws {
        try await perform(id, .identifyingSpeakers) { [weak self] in
            guard let self, let tracks = try self.keptTracks(id) else { return }
            self.report(id, .identifyingSpeakers, done: 0, total: tracks.count)
            var segments: [MeetingSegment] = []
            var prints: [String: VoicePrint] = [:]
            var warning: String?
            for (index, (track, url)) in tracks.enumerated() {
                try Task.checkCancellation()
                // The microphone is one person; only the other side can hold several voices.
                let separate = track.speaker == .them
                let words = try await diarizer.words(url, identifySpeakers: separate)
                let turns = MeetingTurns.segments(words, speaker: track.speaker, offset: track.offset, identified: separate)
                for segment in turns { MeetingSegment.insert(segment, into: &segments) }
                if separate, let printer = self.voicePrinter {
                    do { prints = try await Self.voiceprints(turns, of: url, offset: track.offset, printer) } catch is CancellationError {
                        throw CancellationError()
                    } catch { warning = MeetingError.voicesUnreadable.localizedDescription + " " + error.localizedDescription }
                }
                self.report(id, .identifyingSpeakers, done: index + 1, total: tracks.count)
            }
            try Task.checkCancellation()
            guard var current = self.meeting(id) else { return }
            current.segments = segments
            current.speechModel = speechModel
            current.warning = warning
            self.save(current)
            self.saveVoices(prints, in: current)
        }
    }

    /// What each voice of a track sounds like, by speaker key; a voice with too little speech is left out.
    static func voiceprints(_ turns: [MeetingSegment], of file: URL, offset: TimeInterval, _ printer: VoicePrinting) async throws -> [String: VoicePrint] {
        let spans = Dictionary(grouping: turns, by: \.speakerKey).mapValues { $0.map { ($0.start - offset)...max($0.start, $0.end) - offset } }
        let voices = try await Task.detached(priority: .utility) {
            let pcm = try MeetingAudioFile.pcm(file)
            return spans.sorted { $0.key < $1.key }.compactMap { key, spans in
                VoiceSpeech.windows(pcm, spans: spans).map { (key: key, windows: $0.windows, seconds: $0.seconds) }
            }
        }.value
        guard !voices.isEmpty else { return [:] }
        let values = try await printer.voiceprints(voices.map(\.windows))
        return Dictionary(uniqueKeysWithValues: zip(voices, values).map {
            ($0.key, VoicePrint(model: printer.model, seconds: $0.seconds, values: $1))
        })
    }

    /// The tracks whose files exist; throws when none does.
    func keptTracks(_ id: UUID) throws -> [(MeetingAudioTrack, URL)]? {
        guard let meeting = meeting(id) else { return nil }
        let tracks = meeting.audio.map { ($0, audioURL($0)) }.filter { FileManager.default.fileExists(atPath: $0.1.path) }
        guard !tracks.isEmpty else { throw MeetingError.recordingMissing }
        return tracks
    }
}
