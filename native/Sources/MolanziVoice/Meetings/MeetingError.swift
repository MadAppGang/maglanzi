import Foundation

public enum MeetingError: LocalizedError, Equatable {
    case microphoneDenied, microphoneFailed
    case systemAudioUnavailable, systemAudioDenied, systemAudioFailed(Int32)
    case alreadyRecording, calendarDenied, recordingMissing
    case transcriptionFailed(String)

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
        }
    }
}
