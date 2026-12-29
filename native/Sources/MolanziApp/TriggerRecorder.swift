import AppKit
import Combine
import SwiftUI
import MolanziCore

/// Records one keyboard trigger from this app's own key events. No global keyboard monitor is installed.
///
/// While it records, the keyboard trigger tap is turned off, so an existing trigger's chord reaches this window
/// instead of being consumed.
@MainActor
final class TriggerRecorder: ObservableObject, RecordingCaptureHost {
    struct RecordingResult: Equatable {
        let id = UUID()
        let chord: KeyChord
    }
    @Published private(set) var result: RecordingResult?
    @Published private(set) var isRecording = false
    @Published private(set) var preview = ""
    @Published var error: String?
    /// Told when recording starts and stops, to turn the keyboard tap off and on.
    var onRecordingChange: ((Bool) -> Void)?
    weak var captureView: NSView?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []
    private weak var window: NSWindow?
    private weak var previousResponder: NSResponder?
    private var session = TriggerRecordingSession()

    func start(window: NSWindow?) {
        stop()
        result = nil
        error = nil
        session = TriggerRecordingSession()
        preview = ""
        guard let window = captureView?.window ?? window else {
            error = "Recording paused. Record again to continue."
            return
        }
        self.window = window
        previousResponder = window.firstResponder
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let captureView { window.makeFirstResponder(captureView) }
        isRecording = true
        onRecordingChange?(true)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            return self.receive(event)
        }
        for name in [NSApplication.didResignActiveNotification, NSWindow.willCloseNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if name == NSApplication.didResignActiveNotification || note.object as? NSWindow === self.window {
                        self.pause()
                    }
                }
            })
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        if let window, window.firstResponder === captureView, let previousResponder {
            window.makeFirstResponder(previousResponder)
        }
        previousResponder = nil
        window = nil
        preview = ""
        if isRecording {
            isRecording = false
            onRecordingChange?(false)
        }
    }

    /// Finishes with a chord chosen without pressing it, such as a modifier from the menu.
    func choose(_ chord: KeyChord) {
        stop()
        error = nil
        result = RecordingResult(chord: chord)
    }

    private func pause() {
        stop()
        session = TriggerRecordingSession()
        error = "Recording paused. Record again to continue."
    }

    private func receive(_ event: NSEvent) -> NSEvent? {
        guard isRecording, let window, window.isVisible else {
            pause()
            return event
        }
        let flags = UInt64(event.modifierFlags.rawValue)
        do {
            switch event.type {
            case .flagsChanged: try session.receiveFlagsChanged(keyCode: event.keyCode, flags: flags)
            case .keyDown: try session.receiveKeyDown(keyCode: event.keyCode, flags: flags, isRepeat: event.isARepeat)
            case .keyUp: session.receiveKeyUp(keyCode: event.keyCode, flags: flags)
            default: break
            }
            preview = session.preview
            if let chord = session.chord { choose(chord) }
        } catch {
            // A rejected key keeps the recorder listening, so the next try needs no extra click.
            self.error = error.localizedDescription
            session = TriggerRecordingSession()
            preview = ""
        }
        // Every key is a candidate while recording, including Return, Esc and Command-Q.
        return nil
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }
}

/// The popover content that records a trigger, or takes a modifier on its own from a menu.
struct TriggerRecorderView: View {
    @ObservedObject var model: AppModel
    let title: String
    /// Returns true when the chord was accepted; the popover then closes.
    let submit: (KeyChord) -> Bool
    @Environment(\.dismiss) private var dismiss
    @StateObject private var recorder = TriggerRecorder()
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.headline)
            VStack(alignment: .leading, spacing: 8) {
                if recorder.isRecording {
                    HStack(spacing: 7) {
                        Circle().fill(Color.red).frame(width: 7, height: 7)
                        Text(model.l("Recording")).font(.callout)
                    }
                    Text(model.l("Press a key combination, or press and release a modifier on its own."))
                        .font(.callout).foregroundStyle(.secondary)
                }
                Text(recorder.preview.isEmpty ? (recorder.isRecording ? "…" : model.l("Not recorded")) : recorder.preview + " …")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(recorder.preview.isEmpty ? Color.secondary : Palette.accent)
            }.frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
                .padding(12).background(Palette.background, in: RoundedRectangle(cornerRadius: 8))
            if let error = recorder.error {
                Text(model.displayError(error)).font(.callout).foregroundStyle(Palette.warning)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Menu {
                    ForEach(ModifierKey.canonicalOrder, id: \.self) { key in
                        Button(model.l(key.title)) { recorder.choose(.modifier(key)) }
                    }
                } label: { Label(model.l("Modifier alone"), systemImage: "command") }
                    .menuStyle(.borderlessButton).fixedSize()
                    .help(model.l("Use a modifier pressed and released on its own, left and right told apart."))
                Spacer()
                if !recorder.isRecording {
                    Button { recorder.start(window: NSApp.keyWindow) } label: {
                        Label(model.l("Record again"), systemImage: "record.circle")
                    }
                }
                Button(model.l("Cancel")) { recorder.stop(); dismiss() }
            }
        }
        .padding(18).frame(width: 380)
        .background(ShortcutRecordingFocus(recorder: recorder).frame(width: 0, height: 0))
        .onAppear {
            recorder.onRecordingChange = { [model] recording in model.setKeyboardRecording(recording) }
            // The popover window exists only after the first layout pass.
            DispatchQueue.main.async { recorder.start(window: NSApp.keyWindow) }
        }
        .onChange(of: recorder.result) { _, result in
            guard let result else { return }
            guard !submit(result.chord) else { dismiss(); return }
            let reason = model.notice
            recorder.start(window: NSApp.keyWindow)
            recorder.error = reason
        }
        .onDisappear { recorder.stop() }
    }
}
