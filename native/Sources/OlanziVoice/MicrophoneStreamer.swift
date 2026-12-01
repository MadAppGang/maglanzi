import AVFoundation
import Foundation

/// Delivers 16 kHz mono PCM while recording and keeps the whole recording in memory.
final class MicrophoneStreamer: VoiceRecording, @unchecked Sendable {
    var onAudio: ((Data) -> Void)?
    var source: String? { AVCaptureDevice.default(for: .audio)?.localizedName }
    private static let maximumBytes = 300 * 32_000
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private var pcm = Data()
    private var peak: Float = -120
    private var measured: Date?
    private var fresh = false
    private var observer: NSObjectProtocol?
    private var running = false

    func start() throws {
        do { try startEngine() } catch { stopEngine(); throw VoiceError.recordingFailed }
        running = true
        // Connecting or removing a microphone stops the engine; continue on the new one.
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self, self.running else { return }
            self.stopEngine()
            try? self.startEngine()
        }
    }

    func stop() -> Data? {
        running = false
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        stopEngine()
        onAudio = nil
        lock.lock(); defer { lock.unlock() }
        defer { pcm = Data() }
        return Wave.file(pcm)
    }

    private func stopEngine() {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    private func startEngine() throws {
        let format = engine.inputNode.outputFormat(forBus: 0)
        // A tap with an empty format raises an exception when there is no microphone.
        guard format.sampleRate > 0, format.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: format, to: target) else { throw VoiceError.recordingFailed }
        engine.inputNode.installTap(onBus: 0, bufferSize: 2_048, format: format) { [weak self] buffer, _ in
            guard let data = Self.convert(buffer, converter, target) else { return }
            self?.accept(data)
        }
        engine.prepare()
        try engine.start()
    }

    /// Buffers are longer than the interval between readings; a gap repeats the last one.
    func level() -> Float? {
        lock.lock(); defer { lock.unlock() }
        guard let measured, Date().timeIntervalSince(measured) < 0.5 else { return -120 }
        fresh = false
        return peak
    }

    static func decibels(_ data: Data) -> Float {
        let top = Wave.floats(data).reduce(Float(0)) { max($0, abs($1)) }
        return top > 0 ? 20 * log10(top) : -120
    }

    private func accept(_ data: Data) {
        let level = Self.decibels(data)
        lock.lock()
        peak = fresh ? max(peak, level) : level
        fresh = true
        measured = Date()
        let fits = pcm.count + data.count <= Self.maximumBytes
        if fits { pcm.append(data) }
        lock.unlock()
        if fits { onAudio?(data) }
    }

    static func convert(_ buffer: AVAudioPCMBuffer, _ converter: AVAudioConverter, _ target: AVAudioFormat) -> Data? {
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * target.sampleRate / buffer.format.sampleRate) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var supplied = false
        let status = converter.convert(to: output, error: nil) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true
            state.pointee = .haveData
            return buffer
        }
        guard status != .error, output.frameLength > 0, let samples = output.int16ChannelData else { return nil }
        return Data(bytes: samples[0], count: Int(output.frameLength) * 2)
    }
}

enum Wave {
    /// A WAV file around 16 kHz mono 16-bit samples.
    static func file(_ pcm: Data) -> Data {
        var data = Data("RIFF".utf8)
        func add<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        add(UInt32(36 + pcm.count))
        data.append(Data("WAVEfmt ".utf8))
        add(UInt32(16)); add(UInt16(1)); add(UInt16(1)); add(UInt32(16_000)); add(UInt32(32_000)); add(UInt16(2)); add(UInt16(16))
        data.append(Data("data".utf8))
        add(UInt32(pcm.count))
        data.append(pcm)
        return data
    }
}
