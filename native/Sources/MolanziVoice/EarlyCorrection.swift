import Foundation
import MolanziCore

/// Corrects the words heard so far, so that the correction of the final text is already running when it is needed.
final class EarlyCorrection: @unchecked Sendable {
    struct Timing: Sendable {
        /// Seconds without new words that count as a pause.
        var pause = 0.6
        /// Seconds between corrections while the words keep coming; longer texts wait longer.
        var gap = 1.5
    }

    /// One request. Its steps enter the trace only when its result is used.
    final class Draft: @unchecked Sendable {
        let text: String
        /// The screen context its request was sent with.
        let screen: ScreenContextValue?
        private let lock = NSLock()
        private var stepValues: [DictationStep] = []
        private var endedValue = false
        private var failedValue = false
        fileprivate(set) var task: Task<RewriteResult, Error>!

        init(_ text: String, screen: ScreenContextValue? = nil) {
            self.text = text
            self.screen = screen
        }
        var steps: [DictationStep] { lock.withLock { stepValues } }
        var ended: Bool { lock.withLock { endedValue } }
        var failed: Bool { lock.withLock { failedValue } }
        func add(_ at: Double, _ kind: DictationStep.Kind, _ text: String) {
            lock.withLock {
                if kind == .correcting, let last = stepValues.last, last.kind == .correcting, at - last.at < 0.1 { return }
                stepValues.append(DictationStep(at: at, kind: kind, text: text))
            }
        }
        func end(failed: Bool) { lock.withLock { endedValue = true; failedValue = failed } }
    }

    private let lock = NSLock()
    private let preset: DictationPreset
    private let backend: VoiceBackend
    private let trace: TraceRecorder
    private let timing: Timing
    private let screen: ScreenReading?
    private var latest = ""
    private var revision = 0
    private var released = false
    private var stopped = false
    private var current: Draft?
    private var lastStart: Date?

    init(preset: DictationPreset, backend: VoiceBackend, trace: TraceRecorder, timing: Timing = Timing(), screen: ScreenReading? = nil) {
        self.preset = preset
        self.backend = backend
        self.trace = trace
        self.timing = timing
        self.screen = screen
    }

    static func normalized(_ text: String) -> String { text.split(whereSeparator: \.isWhitespace).joined(separator: " ") }

    func hear(_ text: String) {
        let text = Self.normalized(text)
        lock.lock(); defer { lock.unlock() }
        guard !stopped, !text.isEmpty, text != latest else { return }
        latest = text
        revision += 1
        if released { start(); return }
        let now = Date()
        guard let last = lastStart else {
            lastStart = now
            startAfterPause(revision)
            return
        }
        if current?.ended ?? true, now.timeIntervalSince(last) >= spacing { start() } else { startAfterPause(revision) }
    }

    /// The text heard by now is often already the final one.
    func release() {
        lock.lock(); defer { lock.unlock() }
        released = true
        if !stopped, !latest.isEmpty { start() }
    }

    /// The correction of exactly this text, sent with the same screen context; every other one is dropped.
    func take(_ raw: String, screen: ScreenContextValue? = nil) -> Draft? {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        if let current, current.text == Self.normalized(raw), current.screen == screen, !current.failed { return current }
        current?.task.cancel()
        trace.update { $0.drop(.correct, Date()) }
        return nil
    }

    func cancel() {
        lock.lock(); defer { lock.unlock() }
        stopped = true
        current?.task.cancel()
    }

    private var spacing: Double { max(timing.gap, Double(latest.count) / 150) }

    private func startAfterPause(_ expected: Int) {
        Task { [weak self, pause = timing.pause] in
            try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000))
            self?.paused(expected)
        }
    }

    private func paused(_ expected: Int) {
        lock.lock(); defer { lock.unlock() }
        guard !stopped, revision == expected else { return }
        // Pauses in a long text would otherwise send all of it every time.
        if current != nil, let lastStart, Date().timeIntervalSince(lastStart) < spacing / 2 { return }
        start()
    }

    /// Runs under the lock.
    private func start() {
        guard current?.text != latest else { return }
        current?.task.cancel()
        // Whatever is known about the screen by now; a draft sent without the final context is not used.
        let context = screen?.current
        var preset = preset
        context?.apply(to: &preset)
        let draft = Draft(latest, screen: context)
        current = draft
        lastStart = Date()
        trace.add(.draft, draft.text)
        trace.update { $0.drop(.correct, Date()); $0.begin(.correct, Date()) }
        let began = trace.elapsed
        draft.add(began, .sentInstructions, UnifiedVoiceBackend.cleanupInstructions(preset))
        draft.add(began, .sentText, preset.textProvider == .local ? LocalCleanup.prompt(draft.text) : draft.text)
        draft.task = Task { [backend, preset, trace, weak self] in
            do {
                let edited = try await backend.rewrite(draft.text, preset: preset) { text in
                    guard !Task.isCancelled else { return }
                    draft.add(trace.elapsed, .correcting, text)
                    // A new correction replaces the visible one once it is as long.
                    trace.update { if text.count >= $0.correction.count { $0.correction = text } }
                }
                try Task.checkCancellation()
                let text = edited.text.trimmingCharacters(in: .whitespacesAndNewlines)
                draft.add(trace.elapsed, .corrected, text.isEmpty ? draft.text : text)
                if let usage = edited.usage { draft.add(trace.elapsed, .usage, usage) }
                draft.end(failed: false)
                trace.update { if !text.isEmpty { $0.correction = text }; $0.end(.correct, Date()) }
                return edited
            } catch {
                draft.end(failed: true)
                // A refused request is not repeated with every new word.
                if !Task.isCancelled { self?.stop() }
                throw error
            }
        }
    }

    private func stop() { lock.lock(); stopped = true; lock.unlock() }
}
