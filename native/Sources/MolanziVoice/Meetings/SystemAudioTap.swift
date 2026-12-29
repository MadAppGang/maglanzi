import AVFoundation
import CoreAudio
import Foundation

/// Everything this Mac plays, except Molanzi's own sound, as 16 kHz mono PCM.
/// macOS has no way to ask for the permission beforehand: starting reveals it.
final class SystemAudioTap: MeetingAudioSource, @unchecked Sendable {
    static var isAvailable: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    static let maximumRestarts = 3
    var onAudio: ((Data) -> Void)?
    var onFailure: ((Error) -> Void)?
    private let queue = DispatchQueue(label: "molanzi.system-audio", qos: .userInitiated)
    private var session: AnyObject?
    private var restarts = 0
    private var listeners: [(object: AudioObjectID, address: AudioObjectPropertyAddress, block: AudioObjectPropertyListenerBlock)] = []

    func start() throws {
        guard #available(macOS 14.2, *) else { throw MeetingError.systemAudioUnavailable }
        restarts = 0
        try open()
    }

    func stop() {
        removeListeners()
        close()
    }

    @available(macOS 14.2, *)
    private func open() throws {
        let session = try TapSession(queue: queue) { [weak self] data in self?.onAudio?(data) }
        self.session = session
        // A new default output or a vanished device leaves the tap without a clock.
        listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice)
        listen(session.output, kAudioDevicePropertyDeviceIsAlive)
        listen(session.aggregate, kAudioDevicePropertyDeviceIsAlive)
    }

    private func close() {
        if #available(macOS 14.2, *) { (session as? TapSession)?.close() }
        session = nil
    }

    private func restart() {
        guard #available(macOS 14.2, *), session != nil else { return }
        removeListeners()
        close()
        restarts += 1
        guard restarts <= Self.maximumRestarts else {
            onFailure?(MeetingError.systemAudioFailed(OSStatus(kAudioHardwareUnspecifiedError)))
            return
        }
        do { try open() } catch { onFailure?(error) }
    }

    private func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) {
        var address = CoreAudioProperty.address(selector)
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.restart() }
        guard AudioObjectAddPropertyListenerBlock(object, &address, .main, block) == noErr else { return }
        listeners.append((object, address, block))
    }

    private func removeListeners() {
        for listener in listeners {
            var address = listener.address
            AudioObjectRemovePropertyListenerBlock(listener.object, &address, .main, listener.block)
        }
        listeners = []
    }
}

/// Turns the input of one IO cycle of the tap's aggregate device into 16 kHz mono PCM.
///
/// The tap reports its own format, but its samples arrive at the rate the aggregate device runs at, which follows
/// the output device (a USB headset may run at 96 kHz while the tap claims 48 kHz). The rate therefore comes from the
/// device, and the frame count of each cycle checks it against the clock. The channel count and the buffer come from
/// the buffer list itself: the tap is the last stream of the aggregate, after any input of the output device.
/// Not thread-safe: every call must come from the device's IO queue.
final class TapAudioReader {
    /// How samples are stored, from the tap's stream format.
    struct SampleFormat: Equatable {
        var isFloat: Bool
        var bytesPerSample: Int

        static let float32 = SampleFormat(isFloat: true, bytesPerSample: 4)

        init(isFloat: Bool, bytesPerSample: Int) {
            self.isFloat = isFloat
            self.bytesPerSample = bytesPerSample
        }

        init(_ description: AudioStreamBasicDescription) {
            let bytes = Int(description.mBitsPerChannel / 8)
            isFloat = description.mFormatFlags & kAudioFormatFlagIsFloat != 0
            bytesPerSample = [2, 4].contains(bytes) ? bytes : 4
        }
    }

    static let commonRates: [Double] = [8_000, 11_025, 16_000, 22_050, 24_000, 32_000, 44_100, 48_000, 88_200, 96_000, 176_400, 192_000]
    /// Seconds of audio counted before the frame count may correct the rate.
    static let checkSeconds = 2.0

    let sampleFormat: SampleFormat
    private(set) var sampleRate: Double
    private let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: MeetingAudioFormat.sampleRate, channels: 1, interleaved: true)!
    private var converter: AVAudioConverter?
    private var converterRate: Double = 0
    private var measuredFrames = 0
    private var measureStart: Double?
    /// The rate the last count pointed to, when it was not the current one.
    private var suspectedRate: Double?

    init(sampleRate: Double, sampleFormat: SampleFormat = .float32) {
        self.sampleRate = sampleRate > 0 ? sampleRate : 48_000
        self.sampleFormat = sampleFormat
    }

    /// The device announced another rate.
    func setSampleRate(_ rate: Double) {
        guard rate > 0, rate != sampleRate else { return }
        sampleRate = rate
        suspectedRate = nil
        measureStart = nil
        measuredFrames = 0
    }

    /// The tap's samples of one cycle, all channels mixed down to one.
    func mono(_ list: UnsafeMutableAudioBufferListPointer) -> [Float] {
        guard let buffer = list.last, let data = buffer.mData, buffer.mDataByteSize > 0 else { return [] }
        let channels = max(1, Int(buffer.mNumberChannels))
        let frames = Int(buffer.mDataByteSize) / (channels * sampleFormat.bytesPerSample)
        guard frames > 0 else { return [] }
        var samples = [Float](repeating: 0, count: frames)
        let scale = 1 / Float(channels)
        switch (sampleFormat.isFloat, sampleFormat.bytesPerSample) {
        case (true, _):
            let source = data.assumingMemoryBound(to: Float.self)
            for frame in 0..<frames {
                var sum: Float = 0
                for channel in 0..<channels { sum += source[frame * channels + channel] }
                samples[frame] = sum * scale
            }
        case (false, 2):
            let source = data.assumingMemoryBound(to: Int16.self)
            for frame in 0..<frames {
                var sum: Float = 0
                for channel in 0..<channels { sum += Float(source[frame * channels + channel]) / 32_768 }
                samples[frame] = sum * scale
            }
        default:
            let source = data.assumingMemoryBound(to: Int32.self)
            for frame in 0..<frames {
                var sum: Float = 0
                for channel in 0..<channels { sum += Float(source[frame * channels + channel]) / 2_147_483_648 }
                samples[frame] = sum * scale
            }
        }
        return samples
    }

    /// Counts frames against the host clock and moves to the common rate that the count fits.
    /// 44.1 and 48 kHz are only 9% apart, so a small difference counts too, once two counts in a row agree on it.
    /// `seconds` is the cycle's host time.
    func measure(frames: Int, at seconds: Double) {
        guard let start = measureStart else { measureStart = seconds; measuredFrames = 0; return }
        measuredFrames += frames
        let elapsed = seconds - start
        guard elapsed >= Self.checkSeconds else { return }
        let measured = Double(measuredFrames) / elapsed
        if let nearest = Self.commonRates.min(by: { abs($0 - measured) < abs($1 - measured) }), nearest != sampleRate,
           abs(measured - sampleRate) / sampleRate > 0.1 || (abs(measured - nearest) / nearest < 0.02 && suspectedRate == nearest) {
            sampleRate = nearest
            suspectedRate = nil
        } else {
            suspectedRate = Self.commonRates.first { $0 != sampleRate && abs(measured - $0) / $0 < 0.02 }
        }
        measureStart = seconds
        measuredFrames = 0
    }

    /// 16 kHz mono 16-bit PCM of one cycle.
    func convert(_ list: UnsafeMutableAudioBufferListPointer) -> Data? {
        convert(mono(list))
    }

    func convert(_ samples: [Float]) -> Data? {
        guard !samples.isEmpty else { return nil }
        if converter == nil || converterRate != sampleRate {
            guard let source = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) else { return nil }
            converter = AVAudioConverter(from: source, to: target)
            converterRate = sampleRate
        }
        guard let converter, let buffer = AVAudioPCMBuffer(pcmFormat: converter.inputFormat, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return nil }
        samples.withUnsafeBufferPointer { channel.update(from: $0.baseAddress!, count: samples.count) }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        return MicrophoneStreamer.convert(buffer, converter, target)
    }
}

/// One process tap inside a private aggregate device, with the callback that converts its audio.
@available(macOS 14.2, *)
private final class TapSession {
    let output: AudioObjectID
    private(set) var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private var rateListener: AudioObjectPropertyListenerBlock?

    init(queue: DispatchQueue, onAudio: @escaping (Data) -> Void) throws {
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard let output = CoreAudioProperty.value(system, kAudioHardwarePropertyDefaultOutputDevice, as: AudioObjectID.self),
              output != kAudioObjectUnknown, let outputUID = CoreAudioProperty.string(output, kAudioDevicePropertyDeviceUID) else {
            throw MeetingError.systemAudioFailed(OSStatus(kAudioHardwareBadDeviceError))
        }
        self.output = output
        do { try create(outputUID: outputUID, queue: queue, onAudio: onAudio) } catch { close(); throw error }
    }

    private func create(outputUID: String, queue: DispatchQueue, onAudio: @escaping (Data) -> Void) throws {
        let description = CATapDescription(monoGlobalTapButExcludeProcesses: Self.ownProcess().map { [$0] } ?? [])
        description.name = "Molanzi meeting"
        description.isPrivate = true
        description.muteBehavior = .unmuted
        try Self.check(AudioHardwareCreateProcessTap(description, &tap))
        guard let tapFormat = CoreAudioProperty.value(tap, kAudioTapPropertyFormat, as: AudioStreamBasicDescription.self) else {
            throw MeetingError.systemAudioFailed(OSStatus(kAudioHardwareUnsupportedOperationError))
        }

        let settings: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Molanzi meeting audio",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: outputUID]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: description.uuid.uuidString]]
        ]
        try Self.check(AudioHardwareCreateAggregateDevice(settings as CFDictionary, &aggregate))

        // The tap is the aggregate's last input stream; its virtual format tells how samples are stored.
        let streamFormat = Self.inputStreams(aggregate).last
            .flatMap { CoreAudioProperty.value($0, kAudioStreamPropertyVirtualFormat, as: AudioStreamBasicDescription.self) } ?? tapFormat
        guard streamFormat.mFormatID == kAudioFormatLinearPCM else {
            throw MeetingError.systemAudioFailed(OSStatus(kAudioHardwareUnsupportedOperationError))
        }
        let reader = TapAudioReader(sampleRate: Self.nominalRate(aggregate) ?? streamFormat.mSampleRate,
                                    sampleFormat: TapAudioReader.SampleFormat(streamFormat))

        let aggregate = self.aggregate
        let listener: AudioObjectPropertyListenerBlock = { _, _ in
            if let rate = Self.nominalRate(aggregate) { reader.setSampleRate(rate) }
        }
        var address = CoreAudioProperty.address(kAudioDevicePropertyNominalSampleRate)
        if AudioObjectAddPropertyListenerBlock(aggregate, &address, queue, listener) == noErr { rateListener = listener }

        try Self.check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregate, queue) { _, input, inputTime, _, _ in
            let list = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
            let samples = reader.mono(list)
            guard !samples.isEmpty else { return }
            if inputTime.pointee.mFlags.contains(.hostTimeValid) {
                reader.measure(frames: samples.count, at: Double(AudioConvertHostTimeToNanos(inputTime.pointee.mHostTime)) / 1e9)
            }
            if let data = reader.convert(samples) { onAudio(data) }
        })
        try Self.check(AudioDeviceStart(aggregate, procID))
    }

    func close() {
        if let procID {
            AudioDeviceStop(aggregate, procID)
            AudioDeviceDestroyIOProcID(aggregate, procID)
            self.procID = nil
        }
        if let rateListener {
            var address = CoreAudioProperty.address(kAudioDevicePropertyNominalSampleRate)
            AudioObjectRemovePropertyListenerBlock(aggregate, &address, nil, rateListener)
            self.rateListener = nil
        }
        if aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregate) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        aggregate = AudioObjectID(kAudioObjectUnknown)
        tap = AudioObjectID(kAudioObjectUnknown)
    }

    private static func nominalRate(_ device: AudioObjectID) -> Double? {
        CoreAudioProperty.value(device, kAudioDevicePropertyNominalSampleRate, as: Float64.self).flatMap { $0 > 0 ? $0 : nil }
    }

    private static func inputStreams(_ device: AudioObjectID) -> [AudioStreamID] {
        var address = CoreAudioProperty.address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var streams = [AudioStreamID](repeating: 0, count: Int(size) / MemoryLayout<AudioStreamID>.size)
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &streams) == noErr else { return [] }
        return Array(streams.prefix(Int(size) / MemoryLayout<AudioStreamID>.size))
    }

    /// Core Audio refuses a tap with an illegal-operation error when the user has not allowed recording this Mac's sound.
    private static func check(_ status: OSStatus) throws {
        guard status != noErr else { return }
        throw status == OSStatus(kAudioHardwareIllegalOperationError) ? MeetingError.systemAudioDenied : MeetingError.systemAudioFailed(status)
    }

    /// The audio object of this process, so that its own sounds stay out of the recording.
    private static func ownProcess() -> AudioObjectID? {
        var address = CoreAudioProperty.address(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid()
        var object = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &object)
        return status == noErr && object != kAudioObjectUnknown ? object : nil
    }
}
