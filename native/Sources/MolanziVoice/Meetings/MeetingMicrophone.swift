import Foundation

/// The default microphone as 16 kHz mono PCM, for as long as a meeting lasts.
final class MeetingMicrophone: MeetingAudioSource {
    var onAudio: ((Data) -> Void)?
    var onFailure: ((Error) -> Void)?
    private let streamer = MicrophoneStreamer(keepsRecording: false)

    func start() throws {
        streamer.onAudio = onAudio
        streamer.onFailure = { [weak self] _ in self?.onFailure?(MeetingError.microphoneFailed) }
        do { try streamer.start() } catch { throw MeetingError.microphoneFailed }
    }

    func stop() { _ = streamer.stop() }
}
