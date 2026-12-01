import AVFoundation
import Foundation

/// The default microphone as 16 kHz mono PCM, for as long as a meeting lasts.
final class MeetingMicrophone: MeetingAudioSource, @unchecked Sendable {
    var onAudio: ((Data) -> Void)?
    var onFailure: ((Error) -> Void)?
    private let engine = AVAudioEngine()
    private var observer: NSObjectProtocol?

    func start() throws {
        do { try startEngine() } catch { stopEngine(); throw MeetingError.microphoneFailed }
        // Connecting or removing a microphone stops the engine; continue on the new one.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self else { return }
            self.stopEngine()
            do { try self.startEngine() } catch { self.onFailure?(MeetingError.microphoneFailed) }
        }
    }

    func stop() {
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        stopEngine()
    }

    private func stopEngine() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    private func startEngine() throws {
        let format = engine.inputNode.outputFormat(forBus: 0)
        // A tap with an empty format raises an exception when there is no microphone.
        guard format.sampleRate > 0, format.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: MeetingAudioFormat.sampleRate, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: format, to: target) else { throw MeetingError.microphoneFailed }
        engine.inputNode.installTap(onBus: 0, bufferSize: 4_096, format: format) { [weak self] buffer, _ in
            guard let data = MicrophoneStreamer.convert(buffer, converter, target) else { return }
            self?.onAudio?(data)
        }
        engine.prepare()
        try engine.start()
    }
}
