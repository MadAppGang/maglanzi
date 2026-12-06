import CoreAudio
import Foundation
import MolanziCore

/// An audio device with at least one input stream.
public struct AudioInputDevice: Equatable, Sendable {
    public var id: AudioDeviceID
    /// Stable across reconnects and restarts, unlike `id`.
    public var uid: String
    public var name: String

    public init(id: AudioDeviceID, uid: String, name: String) {
        self.id = id
        self.uid = uid
        self.name = name
    }

    public var saved: SavedMicrophone { SavedMicrophone(uid: uid, name: name) }
}

/// The device a dictation records from.
public enum MicrophoneSelection: Equatable, Sendable {
    /// No microphone was chosen: the system default input.
    case systemDefault
    case device(AudioInputDevice)
    /// The chosen microphone is not connected, so the system default input is used.
    case missing(SavedMicrophone)

    public init(_ saved: SavedMicrophone?, among devices: [AudioInputDevice]) {
        guard let saved else { self = .systemDefault; return }
        if let device = devices.first(where: { $0.uid == saved.uid }) { self = .device(device) }
        else { self = .missing(saved) }
    }

    public var device: AudioInputDevice? {
        if case .device(let device) = self { return device }
        return nil
    }

    /// Why the recording does not use the chosen microphone; nil when it does.
    public var note: String? {
        guard case .missing(let saved) = self else { return nil }
        return "The microphone " + saved.name + " is not connected, so the system default input was used."
    }
}

/// One entry of a microphone picker.
public struct MicrophoneOption: Equatable, Identifiable, Sendable {
    /// nil is the system default.
    public var microphone: SavedMicrophone?
    public var title: String
    public var id: String { microphone?.uid ?? "" }

    /// System default first, then every connected input by name, then the saved one when it is not connected.
    public static func list(saved: SavedMicrophone?, devices: [AudioInputDevice]) -> [MicrophoneOption] {
        var options = [MicrophoneOption(microphone: nil, title: "System default")]
        options += devices.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            .map { MicrophoneOption(microphone: $0.saved, title: $0.name) }
        if let saved, !devices.contains(where: { $0.uid == saved.uid }) {
            options.append(MicrophoneOption(microphone: saved, title: saved.name + " (not connected)"))
        }
        return options
    }
}

/// Reads the audio inputs from Core Audio.
public enum AudioInputDevices {
    private static let system = AudioObjectID(kAudioObjectSystemObject)

    public static func current() -> [AudioInputDevice] {
        (CoreAudioProperty.objects(system, kAudioHardwarePropertyDevices) ?? [])
            .filter(CoreAudioProperty.hasInput)
            .compactMap(device)
    }

    public static func systemDefault() -> AudioInputDevice? {
        CoreAudioProperty.value(system, kAudioHardwarePropertyDefaultInputDevice, as: AudioDeviceID.self).flatMap(device)
    }

    static func device(_ id: AudioDeviceID) -> AudioInputDevice? {
        guard id != kAudioObjectUnknown, let uid = CoreAudioProperty.string(id, kAudioDevicePropertyDeviceUID) else { return nil }
        return AudioInputDevice(id: id, uid: uid, name: CoreAudioProperty.string(id, kAudioObjectPropertyName) ?? uid)
    }

    /// Calls `onChange` on the main queue whenever a device is added or removed, until the result is released.
    public static func observe(_ onChange: @escaping () -> Void) -> AnyObject {
        DeviceListObservation(onChange)
    }
}

private final class DeviceListObservation {
    private var address = CoreAudioProperty.address(kAudioHardwarePropertyDevices)
    private let block: AudioObjectPropertyListenerBlock
    private let registered: Bool

    init(_ onChange: @escaping () -> Void) {
        block = { _, _ in onChange() }
        registered = AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block) == noErr
    }

    deinit {
        if registered { AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, block) }
    }
}
