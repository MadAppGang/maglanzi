import CoreAudio
import Foundation

/// A process that records from a microphone.
struct MicrophoneProcess: Equatable, Sendable {
    var pid: pid_t
    var bundleID: String?
}

/// What Core Audio can tell about microphone use.
enum MicrophoneActivity: Equatable, Sendable {
    /// Every process with a running input stream.
    case processes([MicrophoneProcess])
    /// macOS without per-process audio objects tells only whether some input device runs.
    case deviceRunning(Bool)
}

/// Watches Core Audio for processes that start or stop recording. Calls back on the main queue.
final class MicrophoneActivityMonitor {
    var onChange: ((MicrophoneActivity) -> Void)?
    private var listeners: [(object: AudioObjectID, address: AudioObjectPropertyAddress, block: AudioObjectPropertyListenerBlock)] = []
    private var processObjects: [AudioObjectID] = []
    private var inputDevices: [AudioObjectID] = []
    private var perProcess = false

    func start() {
        guard listeners.isEmpty else { return }
        if let objects = CoreAudioProperty.objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) {
            perProcess = true
            listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) { [weak self] in self?.processListChanged() }
            watchProcesses(objects)
        } else {
            listen(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) { [weak self] in self?.devicesChanged() }
            watchDevices()
        }
        report()
    }

    func stop() {
        for listener in listeners {
            var address = listener.address
            AudioObjectRemovePropertyListenerBlock(listener.object, &address, .main, listener.block)
        }
        listeners = []
        processObjects = []
        inputDevices = []
    }

    private func processListChanged() {
        let objects = CoreAudioProperty.objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) ?? []
        removeListeners { processObjects.contains($0) }
        watchProcesses(objects)
        report()
    }

    private func watchProcesses(_ objects: [AudioObjectID]) {
        processObjects = objects
        for object in objects { listen(object, kAudioProcessPropertyIsRunningInput) { [weak self] in self?.report() } }
    }

    private func devicesChanged() {
        removeListeners { inputDevices.contains($0) }
        watchDevices()
        report()
    }

    private func watchDevices() {
        inputDevices = (CoreAudioProperty.objects(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) ?? [])
            .filter { CoreAudioProperty.hasInput($0) }
        for device in inputDevices { listen(device, kAudioDevicePropertyDeviceIsRunningSomewhere) { [weak self] in self?.report() } }
    }

    private func report() {
        if perProcess {
            let running = processObjects.filter { CoreAudioProperty.uint32($0, kAudioProcessPropertyIsRunningInput) == 1 }
            onChange?(.processes(running.compactMap { object in
                CoreAudioProperty.value(object, kAudioProcessPropertyPID, as: pid_t.self)
                    .map { MicrophoneProcess(pid: $0, bundleID: CoreAudioProperty.string(object, kAudioProcessPropertyBundleID)) }
            }))
        } else {
            onChange?(.deviceRunning(inputDevices.contains { CoreAudioProperty.uint32($0, kAudioDevicePropertyDeviceIsRunningSomewhere) == 1 }))
        }
    }

    private func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ action: @escaping () -> Void) {
        var address = CoreAudioProperty.address(selector)
        let block: AudioObjectPropertyListenerBlock = { _, _ in action() }
        guard AudioObjectAddPropertyListenerBlock(object, &address, .main, block) == noErr else { return }
        listeners.append((object, address, block))
    }

    private func removeListeners(where matches: (AudioObjectID) -> Bool) {
        listeners.removeAll { listener in
            guard matches(listener.object) else { return false }
            var address = listener.address
            AudioObjectRemovePropertyListenerBlock(listener.object, &address, .main, listener.block)
            return true
        }
    }
}

/// Reads Core Audio object properties.
enum CoreAudioProperty {
    static func address(_ selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func value<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, as type: T.Type,
                         scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> T? {
        var address = address(selector, scope: scope)
        guard AudioObjectHasProperty(object, &address) else { return nil }
        var size = UInt32(MemoryLayout<T>.size)
        let pointer = UnsafeMutablePointer<T>.allocate(capacity: 1)
        defer { pointer.deallocate() }
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, pointer) == noErr else { return nil }
        return pointer.pointee
    }

    static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        value(object, selector, as: UInt32.self)
    }

    static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        guard AudioObjectHasProperty(object, &address) else { return nil }
        var size = UInt32(MemoryLayout<CFString?>.size)
        var value: Unmanaged<CFString>?
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        let string = value.takeRetainedValue() as String
        return string.isEmpty ? nil : string
    }

    /// nil when the property does not exist on this macOS.
    static func objects(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [AudioObjectID]? {
        var address = address(selector)
        guard AudioObjectHasProperty(object, &address) else { return nil }
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr else { return nil }
        var objects = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &objects) == noErr else { return nil }
        return Array(objects.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    static func hasInput(_ device: AudioObjectID) -> Bool {
        var address = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
        var size: UInt32 = 0
        return AudioObjectGetPropertyDataSize(device, &address, 0, nil, &size) == noErr && size > 0
    }
}
