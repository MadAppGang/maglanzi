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

/// One process tap inside a private aggregate device, with the callback that converts its audio.
@available(macOS 14.2, *)
private final class TapSession {
    let output: AudioObjectID
    private(set) var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?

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

        guard var stream = CoreAudioProperty.value(tap, kAudioTapPropertyFormat, as: AudioStreamBasicDescription.self),
              let format = AVAudioFormat(streamDescription: &stream),
              let target = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: MeetingAudioFormat.sampleRate, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: format, to: target) else {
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

        try Self.check(AudioDeviceCreateIOProcIDWithBlock(&procID, aggregate, queue) { _, input, _, _, _ in
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil),
                  buffer.frameLength > 0, let data = MicrophoneStreamer.convert(buffer, converter, target) else { return }
            onAudio(data)
        })
        try Self.check(AudioDeviceStart(aggregate, procID))
    }

    func close() {
        if let procID {
            AudioDeviceStop(aggregate, procID)
            AudioDeviceDestroyIOProcID(aggregate, procID)
            self.procID = nil
        }
        if aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregate) }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        aggregate = AudioObjectID(kAudioObjectUnknown)
        tap = AudioObjectID(kAudioObjectUnknown)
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
