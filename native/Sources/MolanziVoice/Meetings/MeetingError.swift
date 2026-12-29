import Foundation

public enum MeetingError: LocalizedError, Equatable {
    case microphoneDenied, microphoneFailed
    case systemAudioUnavailable, systemAudioDenied, systemAudioFailed(Int32)
    case alreadyRecording, calendarDenied, recordingMissing
    case transcriptionFailed(String)
    case streamingModel(String), speakersUnsupported, busy
    case noTextModel, nothingToSummarize, summaryUnreadable, compactionFailed, voicesUnreadable

    public var errorDescription: String? {
        switch self {
        case .microphoneDenied: return "Molanzi has no access to the microphone. Allow it in System Settings > Privacy & Security > Microphone."
        case .microphoneFailed: return "The microphone could not be started."
        case .systemAudioUnavailable: return "Recording the other participants needs macOS 14.2 or later, so only your microphone is recorded."
        case .systemAudioDenied:
            return "Molanzi may not record this Mac's sound, so only your microphone is recorded. Allow it in System Settings > Privacy & Security > Screen & System Audio Recording."
        case .systemAudioFailed(let status): return "This Mac's sound could not be recorded (Core Audio error \(status)), so only your microphone is recorded."
        case .alreadyRecording: return "A meeting is already being recorded."
        case .calendarDenied: return "Molanzi has no access to your calendars. Allow it in System Settings > Privacy & Security > Calendars."
        case .recordingMissing: return "The recording of this meeting was not kept, so it cannot be transcribed again."
        case .transcriptionFailed(let reason): return "Some parts of the meeting could not be transcribed. " + reason
        case .streamingModel(let model):
            return "The speech model " + model + " only transcribes live speech. Choose a model that transcribes recordings."
        case .speakersUnsupported:
            return "This speech model cannot tell speakers apart. Choose an ElevenLabs or Deepgram model."
        case .compactionFailed: return "The recording could not be converted to compact audio."
        case .voicesUnreadable: return "The voices of this meeting could not be compared with the people you know."
        case .busy: return "Molanzi is already working on this meeting."
        case .noTextModel: return "This dictation has no text model. Choose one to write summaries."
        case .nothingToSummarize: return "This meeting has no transcript to summarize."
        case .summaryUnreadable: return "The text model did not return a summary Molanzi could read. Try again or choose another model."
        }
    }
}
