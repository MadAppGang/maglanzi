import Foundation

/// Continuous recording state takes only events from the caller; it never listens to the keyboard, sends events or reads the system clock.
public struct MacroRecordingSession {
    public private(set) var steps: [MacroStep] = []
    public private(set) var isRecording = true
    public private(set) var error: String?
    public var hasPendingChord: Bool { !chord.candidate.isEmpty }

    private let recordDelays: Bool
    private var chord = ShortcutRecordingSession()
    private var previousRelease: TimeInterval?
    private var pendingDelay: TimeInterval?

    public init(recordDelays: Bool) { self.recordDelays = recordDelays }

    public mutating func receiveKeyDown(keyCode: UInt16, flags: UInt64,
                                        isRepeat: Bool = false, at time: TimeInterval) {
        guard !isRepeat else { return }
        receive(at: time) { try $0.receiveKeyDown(keyCode: keyCode, flags: flags) }
    }

    public mutating func receiveKeyUp(keyCode: UInt16, flags: UInt64, at time: TimeInterval) {
        receive(at: time) { try $0.receiveKeyUp(keyCode: keyCode, flags: flags) }
    }

    public mutating func receiveFlagsChanged(keyCode: UInt16, flags: UInt64, at time: TimeInterval) {
        receive(at: time) { try $0.receiveFlagsChanged(keyCode: keyCode, flags: flags) }
    }

    /// On manual stop or leaving the screen, discard only the combination not yet fully released.
    public mutating func stop() {
        isRecording = false
        chord = ShortcutRecordingSession()
        pendingDelay = nil
    }

    public mutating func interrupt() {
        guard isRecording else { return }
        fail("Recording stopped because the window lost focus. Completed steps were kept.")
    }

    private mutating func fail(_ message: String) {
        error = message
        stop()
    }

    private mutating func receive(at time: TimeInterval,
                                   _ update: (inout ShortcutRecordingSession) throws -> Void) {
        guard isRecording else { return }
        guard time.isFinite else { fail("Invalid recording time. Recording stopped and completed steps were kept."); return }
        var next = chord
        do { try update(&next) }
        catch { fail(error.localizedDescription); return }
        if chord.candidate.isEmpty && !next.candidate.isEmpty {
            // Wait from the full release of the previous group to the first press of the next; the first group records no start delay.
            if recordDelays, let previousRelease {
                let interval = max(0, time - previousRelease)
                guard interval <= 10 else {
                    fail("The gap between keys exceeded 10 seconds. Recording stopped and completed steps were kept.")
                    return
                }
                // Millisecond precision so the recording exports as QMK wait_ms; gaps under 50 ms are dropped.
                pendingDelay = interval >= 0.05 ? (interval * 1000).rounded() / 1000 : nil
            }
            let required = pendingDelay == nil ? 1 : 2
            guard steps.count + required <= 32 else {
                fail("The 32-step limit leaves insufficient space for the next shortcut and delay.")
                return
            }
        }
        chord = next
        guard chord.isComplete else { return }
        // A keyboard step is committed together with its preceding delay, so an unfinished combination never leaves an orphan delay.
        if let pendingDelay { steps.append(.delay(pendingDelay)) }
        steps.append(.keyboard(chord.candidate))
        previousRelease = time
        self.pendingDelay = nil
        chord = ShortcutRecordingSession()
        if steps.count == 32 { fail("The 32-step limit was reached. Recording stopped.") }
    }
}
