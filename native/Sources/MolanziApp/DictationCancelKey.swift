import Carbon.HIToolbox
import Combine
import MolanziVoice

/// Esc cancels a dictation at once, while it listens, transcribes or corrects. The key is taken from
/// other apps only while a dictation runs; the rest of the time Esc goes where it always goes.
@MainActor
final class DictationCancelKey {
    private let monitor: DictationMonitor
    private var subscription: AnyCancellable?
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?

    init(monitor: DictationMonitor) {
        self.monitor = monitor
        subscription = monitor.$progress.receive(on: DispatchQueue.main).sink { [weak self] progress in
            MainActor.assumeIsolated { self?.listen(progress?.active == true) }
        }
    }

    private func listen(_ on: Bool) {
        if on, hotKey == nil {
            installHandler()
            var ref: EventHotKeyRef?
            let id = EventHotKeyID(signature: OSType(0x4D4C_5A43), id: 1)
            if RegisterEventHotKey(UInt32(kVK_Escape), 0, id, GetEventDispatcherTarget(), 0, &ref) == noErr { hotKey = ref }
        } else if !on, let ref = hotKey {
            UnregisterEventHotKey(ref)
            hotKey = nil
        }
    }

    private func installHandler() {
        guard handler == nil else { return }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetEventDispatcherTarget(), { _, _, data in
            guard let data else { return OSStatus(eventNotHandledErr) }
            let key = Unmanaged<DictationCancelKey>.fromOpaque(data).takeUnretainedValue()
            MainActor.assumeIsolated { key.pressed() }
            return noErr
        }, 1, &type, me, &handler)
    }

    private func pressed() {
        monitor.cancelRunning()
        listen(false)
    }
}
