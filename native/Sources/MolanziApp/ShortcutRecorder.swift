import AppKit
import Combine
import SwiftUI
import CoreGraphics
import MolanziCore

/// Intercepts local events in the owning window only while the user is recording. No global keyboard monitor is installed.
@MainActor
final class ShortcutRecorder: ObservableObject {
    struct RecordingResult: Equatable {
        let id = UUID()
        let entries: [KeyEntry]
    }
    @Published private(set) var result: RecordingResult?
    @Published private(set) var isRecording = false
    @Published private(set) var candidate: [KeyEntry]?
    @Published private(set) var error: String?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private var releaseTimer: Timer?
    private weak var window: NSWindow?
    private var session = ShortcutRecordingSession()
    weak var captureView: NSView?
    private weak var previousResponder: NSResponder?
    private var lastInputAt: TimeInterval = 0

    func reset() {
        stop()
        candidate = nil
        result = nil
        session = ShortcutRecordingSession()
        error = nil
    }

    func start(window: NSWindow?) {
        stop()
        candidate = nil
        result = nil
        session = ShortcutRecordingSession()
        error = nil
        guard let window = captureView?.window ?? window else {
            error = "Recording paused. Record again to continue."
            return
        }
        self.window = window
        previousResponder = window.firstResponder
        // An explicit record action takes focus; don't silently reject input just because the window is merely visible.
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let captureView { window.makeFirstResponder(captureView) }
        isRecording = true
        lastInputAt = ProcessInfo.processInfo.systemUptime
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            return self.receive(event)
        }
        for name in [NSApplication.didResignActiveNotification, NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if name == NSApplication.didResignActiveNotification || note.object as? NSWindow === self.window {
                        self.pause()
                    }
                }
            })
        }
        // Command combos can lose key-up events for regular or modifier keys; recheck release only for holds already captured.
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshModifierRelease() }
        }
        releaseTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func stop() {
        releaseTimer?.invalidate()
        releaseTimer = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        if let window, window.firstResponder === captureView, let previousResponder {
            window.makeFirstResponder(previousResponder)
        }
        previousResponder = nil
        window = nil
        isRecording = false
    }

    private func pause() {
        stop()
        candidate = nil
        result = nil
        session = ShortcutRecordingSession()
        error = "Recording paused. Record again to continue."
    }

    private func receive(_ event: NSEvent) -> NSEvent? {
        // A local monitor only receives this app's events; the owning window is the recording boundary.
        // The active flag can update after the input arrives, so don't use it to drop events already delivered to the recording window.
        guard isRecording, let window, window.isVisible else {
            pause()
            return event
        }
        guard event.window == nil || event.window === window else { return event }
        lastInputAt = ProcessInfo.processInfo.systemUptime
        do {
            let flags = UInt64(event.modifierFlags.rawValue)
            switch event.type {
            case .flagsChanged:
                try session.receiveFlagsChanged(keyCode: event.keyCode, flags: flags)
            case .keyDown:
                try session.receiveKeyDown(keyCode: event.keyCode, flags: flags, isRepeat: event.isARepeat)
            case .keyUp:
                try session.receiveKeyUp(keyCode: event.keyCode, flags: flags)
            default: break
            }
            candidate = session.candidate
            if session.isComplete { finish() }
        } catch {
            // A failed recording must not quietly save the part captured so far; stop and ask to record again.
            self.error = error.localizedDescription
            candidate = nil
            stop()
        }
        // Command-Q, Return and Esc are all candidate keys while recording, not passed to menus or buttons.
        return nil
    }

    private func refreshModifierRelease() {
        guard isRecording else { return }
        guard window?.isVisible == true else { pause(); return }
        guard !session.candidate.isEmpty,
              ProcessInfo.processInfo.systemUptime - lastInputAt >= 0.1 else { return }
        do {
            let pressed = Set(session.heldKeyCodes.filter {
                CGEventSource.keyState(.combinedSessionState, key: CGKeyCode($0))
            })
            try session.reconcileReleasedKeys(pressedKeyCodes: pressed,
                                             flags: UInt64(NSEvent.modifierFlags.rawValue))
            if candidate != session.candidate { candidate = session.candidate }
            if session.isComplete { finish() }
        } catch {
            self.error = error.localizedDescription
            candidate = nil
            stop()
        }
    }

    private func finish() {
        let entries = session.candidate
        stop()
        // Each finished result has its own identity, so a quick press and release doesn't depend on SwiftUI observing the intermediate recording state.
        result = RecordingResult(entries: entries)
    }

    deinit {
        releaseTimer?.invalidate()
        if let monitor { NSEvent.removeMonitor(monitor) }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }
}

/// A recorder that takes keyboard focus through an invisible view in its window.
@MainActor
protocol RecordingCaptureHost: AnyObject {
    var captureView: NSView? { get set }
}

extension ShortcutRecorder: RecordingCaptureHost {}

/// Binds recording focus to the control's window, since NSApp.keyWindow may point to another window or be nil.
struct ShortcutRecordingFocus: NSViewRepresentable {
    let recorder: any RecordingCaptureHost
    final class FocusView: NSView {
        override var acceptsFirstResponder: Bool { true }
        override func keyDown(with event: NSEvent) {}
        override func keyUp(with event: NSEvent) {}
    }
    func makeNSView(context: Context) -> FocusView {
        let view = FocusView()
        recorder.captureView = view
        return view
    }
    func updateNSView(_ nsView: FocusView, context: Context) { recorder.captureView = nsView }
}
