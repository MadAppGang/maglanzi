import Foundation
import MolanziCore

/// Turns one WAV piece of a meeting into text.
public protocol MeetingTranscribing: Sendable {
    func transcribe(_ wav: Data) async throws -> String
}

/// Transcribes with a dictation preset, through the same code a dictation uses, local models included.
public struct PresetTranscriber: MeetingTranscribing {
    public let preset: DictationPreset

    public init(preset: DictationPreset) { self.preset = preset }

    public func transcribe(_ wav: Data) async throws -> String {
        let baseURL = preset.baseURL
        return try await RecordingTranscriber.transcribe(wav, preset: preset, key: { VoiceKeychain.key(for: $0, baseURL: baseURL) })
    }
}

/// Transcribes chunks in the order they arrive and keeps the segments in spoken order.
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

    /// Every kept channel of a meeting, cut and transcribed as during the recording.
    static func again(_ tracks: [(MeetingAudioTrack, URL)], _ transcriber: MeetingTranscribing) async throws -> Outcome {
        var outcome = Outcome()
        for (track, url) in tracks {
            let pcm = try await Task.detached { try WaveFileWriter.pcm(url) }.value
            var chunker = MeetingChunker(speaker: track.speaker, threshold: MeetingChunker.threshold(track.speaker), origin: track.offset)
            let chunks = chunker.append(pcm, at: track.offset) + [chunker.finish()].compactMap { $0 }
            for chunk in chunks {
                try Task.checkCancellation()
                do {
                    if let segment = try await segment(chunk, transcriber) { MeetingSegment.insert(segment, into: &outcome.segments) }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    outcome.failures += 1
                    outcome.lastFailure = error.localizedDescription
                }
            }
        }
        return outcome
    }
}

extension MeetingStore {
    /// Transcribes a meeting's kept recordings again with another preset. An earlier transcript survives a total failure.
    public func transcribeAgain(_ id: UUID, preset: DictationPreset) async throws {
        try await transcribeAgain(id, speechModel: preset.speechModel, transcriber: PresetTranscriber(preset: preset))
    }

    func transcribeAgain(_ id: UUID, speechModel: String, transcriber: MeetingTranscribing) async throws {
        guard let meeting = meeting(id) else { return }
        let tracks = meeting.audio.map { ($0, audioURL($0)) }.filter { FileManager.default.fileExists(atPath: $0.1.path) }
        guard !tracks.isEmpty else { throw MeetingError.recordingMissing }
        let outcome = try await MeetingTranscription.again(tracks, transcriber)
        if outcome.segments.isEmpty, outcome.failures > 0 { throw MeetingError.transcriptionFailed(outcome.lastFailure ?? "") }
        guard var current = self.meeting(id) else { return }
        current.segments = outcome.segments
        current.speechModel = speechModel
        current.warning = outcome.failures > 0 ? MeetingError.transcriptionFailed(outcome.lastFailure ?? "").localizedDescription : nil
        save(current)
    }
}
