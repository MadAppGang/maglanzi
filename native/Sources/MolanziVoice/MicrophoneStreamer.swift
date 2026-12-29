import AudioToolbox
import AVFoundation
import CoreAudio
import Foundation
import MolanziCore

/// Delivers 16 kHz mono PCM while recording and, unless told otherwise, keeps up to five minutes of it in memory.
/// Records from the chosen microphone, or from the system default input when none is chosen or it is not connected.
final class MicrophoneStreamer: VoiceRecording, @unchecked Sendable {
    var onAudio: ((Data) -> Void)?
    var onNote: ((String) -> Void)?
    /// The microphone stopped after a successful start and could not be opened again.
    var onFailure: ((Error) -> Void)?
    /// The device recording now, or before the recording starts the one it will use.
    var source: String? { lock.withLock { device?.name } ?? plannedDevice()?.name }
    private let microphone: SavedMicrophone?
    private let keepsRecording: Bool
    private var reportedNote: String?
    private static let maximumBytes = 300 * 32_000
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "molanzi.microphone")
    private var capture: InputCapture?
    private var device: AudioInputDevice?
    private var pcm = Data()
    private var peak: Float = -120
    private var measured: Date?
    private var fresh = false
    private var picker = ChannelPicker()
    private var converter: AVAudioConverter?
    private var observers: [AnyObject] = []
    private var rateObserver: AnyObject?
    private var running = false

    init(microphone: SavedMicrophone? = nil, keepsRecording: Bool = true) {
        self.microphone = microphone
        self.keepsRecording = keepsRecording
    }

    func start() throws {
        try open()
        running = true
        // A microphone plugged in or removed, or a new default input, moves the recording to the device that should be used now.
        let move = { [weak self] in
            guard let self, self.running, self.chosenDevice()?.id != self.lock.withLock({ self.device?.id }) else { return }
            self.reopen()
        }
        observers = [AudioInputDevices.observe(move), AudioInputDevices.observeDefault(move)]
    }

    private func reopen() {
        close()
        do { try open() } catch { onFailure?(error) }
    }

    func stop() -> Data? {
        running = false
        observers = []
        rateObserver = nil
        close()
        queue.sync {}
        onAudio = nil
        lock.lock(); defer { lock.unlock() }
        defer { pcm = Data() }
        return Wave.file(pcm)
    }

    /// The chosen microphone when it is connected, otherwise the system default input.
    private func chosenDevice() -> AudioInputDevice? {
        let selection = selected()
        if let note = selection.note, note != reportedNote {
            reportedNote = note
            onNote?(note)
        }
        return selection.device ?? AudioInputDevices.systemDefault()
    }

    private func plannedDevice() -> AudioInputDevice? {
        selected().device ?? AudioInputDevices.systemDefault()
    }

    private func selected() -> MicrophoneSelection {
        MicrophoneSelection(microphone, among: microphone == nil ? [] : AudioInputDevices.current())
    }

    private func open() throws {
        guard let device = chosenDevice() else { throw VoiceError.recordingFailed }
        do {
            let capture = try InputCapture(device: device.id) { [weak self] samples, rate in
                self?.queue.async { self?.receive(samples, rate: rate) }
            }
            lock.withLock {
                self.capture = capture
                self.device = device
            }
            try capture.start()
            // Another app can change the device's rate; a unit keeps the rate it was opened with.
            rateObserver = AudioInputDevices.observeRate(device.id) { [weak self] in
                guard let self, self.running, let rate = AudioInputDevices.rate(device.id),
                      let open = self.lock.withLock({ self.capture?.rate }), open != rate else { return }
                self.reopen()
            }
        } catch {
            close()
            throw VoiceError.recordingFailed
        }
    }

    private func close() {
        let capture = lock.withLock { () -> InputCapture? in
            defer { self.capture = nil }
            return self.capture
        }
        capture?.stop()
    }

    /// Runs on `queue`: one buffer of every input channel at the device's rate.
    private func receive(_ channels: [[Float]], rate: Double) {
        guard let mono = picker.mono(channels), !mono.isEmpty,
              let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 1, interleaved: false),
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true),
              let buffer = AVAudioPCMBuffer(pcmFormat: source, frameCapacity: AVAudioFrameCount(mono.count)) else { return }
        if converter?.inputFormat != source { converter = AVAudioConverter(from: source, to: target) }
        guard let converter else { return }
        buffer.frameLength = AVAudioFrameCount(mono.count)
        mono.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: mono.count) }
        guard let data = Self.convert(buffer, converter, target) else { return }
        accept(data)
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
        let fits = !keepsRecording || pcm.count + data.count <= Self.maximumBytes
        if fits, keepsRecording { pcm.append(data) }
        let deliver = onAudio
        lock.unlock()
        if fits { deliver?(data) }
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

/// Turns a device's input channels into one voice channel.
///
/// Audio interfaces put each socket on its own channel, so a microphone in the second socket leaves the first silent,
/// and channels past the second often carry the computer's own playback (loopback). The voice is taken from the
/// louder of the first two channels; the choice moves only when the other one is clearly louder, so a stereo
/// microphone does not flip between equal channels.
struct ChannelPicker {
    private(set) var channel = 0
    /// How much louder the other channel must be before the choice moves, in decibels.
    static let margin: Float = 6

    mutating func mono(_ channels: [[Float]]) -> [Float]? {
        guard let first = channels.first else { return nil }
        guard channels.count > 1 else { return first }
        let levels = channels.prefix(2).map(Self.rms)
        let other = 1 - channel
        if levels[other] > 0, levels[channel] == 0 || 20 * log10(levels[other] / levels[channel]) > Self.margin {
            channel = other
        }
        return channels[channel]
    }

    static func rms(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        return (samples.reduce(Float(0)) { $0 + $1 * $1 } / Float(samples.count)).squareRoot()
    }
}

/// Records one input device through its own HAL unit, at the device's sample rate with every channel.
/// The engine's input node keeps the default device's rate after a device change and then delivers silence
/// whenever the rates differ, so a chosen microphone is opened directly instead.
private final class InputCapture {
    typealias Deliver = (_ channels: [[Float]], _ sampleRate: Double) -> Void

    private var unit: AudioUnit?
    private let channels: Int
    let rate: Double
    private let deliver: Deliver
    private let buffers: UnsafeMutableAudioBufferListPointer
    private static let maximumFrames = 16_384

    init(device: AudioDeviceID, deliver: @escaping Deliver) throws {
        self.deliver = deliver
        var description = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                                    componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else { throw VoiceError.recordingFailed }
        var unit: AudioUnit?
        guard AudioComponentInstanceNew(component, &unit) == noErr, let unit else { throw VoiceError.recordingFailed }
        self.unit = unit
        var on: UInt32 = 1, off: UInt32 = 0, device = device
        var format = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &on, 4) == noErr,
              AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &off, 4) == noErr,
              AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device,
                                   UInt32(MemoryLayout<AudioDeviceID>.size)) == noErr,
              AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &format, &size) == noErr,
              format.mSampleRate > 0, format.mChannelsPerFrame > 0 else {
            AudioComponentInstanceDispose(unit)
            throw VoiceError.recordingFailed
        }
        channels = Int(format.mChannelsPerFrame)
        rate = format.mSampleRate
        // The unit cannot change the sample rate of an input, so it hands over the device's own rate as float, one buffer per channel.
        var client = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM,
                                                 mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
                                                 mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                                                 mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 32, mReserved: 0)
        buffers = AudioBufferList.allocate(maximumBuffers: channels)
        for index in 0..<channels {
            buffers[index] = AudioBuffer(mNumberChannels: 1, mDataByteSize: UInt32(Self.maximumFrames * 4),
                                         mData: malloc(Self.maximumFrames * 4))
        }
        var callback = AURenderCallbackStruct(inputProc: { reference, flags, time, bus, frames, _ in
            Unmanaged<InputCapture>.fromOpaque(reference).takeUnretainedValue().render(flags, time, bus, frames)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        guard AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &client, size) == noErr,
              AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0, &callback,
                                   UInt32(MemoryLayout<AURenderCallbackStruct>.size)) == noErr,
              AudioUnitInitialize(unit) == noErr else {
            dispose()
            throw VoiceError.recordingFailed
        }
    }

    deinit { dispose() }

    func start() throws {
        guard let unit, AudioOutputUnitStart(unit) == noErr else { throw VoiceError.recordingFailed }
    }

    func stop() {
        guard let unit else { return }
        AudioOutputUnitStop(unit)
        dispose()
    }

    private func dispose() {
        guard let unit else { return }
        self.unit = nil
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        for buffer in buffers { free(buffer.mData) }
        free(buffers.unsafeMutablePointer)
    }

    private func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>, _ time: UnsafePointer<AudioTimeStamp>,
                        _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        guard let unit, Int(frames) <= Self.maximumFrames else { return noErr }
        for index in 0..<channels { buffers[index].mDataByteSize = frames * 4 }
        let status = AudioUnitRender(unit, flags, time, bus, frames, buffers.unsafeMutablePointer)
        guard status == noErr else { return status }
        let samples = (0..<channels).map { index in
            Array(UnsafeBufferPointer(start: buffers[index].mData!.assumingMemoryBound(to: Float.self), count: Int(frames)))
        }
        deliver(samples, rate)
        return noErr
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
