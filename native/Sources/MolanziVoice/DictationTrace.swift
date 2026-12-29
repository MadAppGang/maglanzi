import Foundation

/// One moment of a dictation, for the live display and the history.
public struct DictationStep: Codable, Equatable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case recording, connected, hearing, released, sentAudio, transcript, fallback
        case sentInstructions, sentText, correcting, corrected, usage, failed, delivered
        /// An early correction of the words heard so far.
        case draft
        /// The chosen microphone was not connected and the system default input was used.
        case microphone
        /// Text recognized in the window the user dictates into.
        case screen
        /// An image model's description of that window.
        case screenDescription
        /// Screen context, or part of it, could not be used; the dictation went on without it.
        case screenSkipped

        public static let screenKinds: Set<Kind> = [.screen, .screenDescription, .screenSkipped]
    }
    public var id = UUID()
    /// Seconds since recording was requested.
    public var at: Double
    public var kind: Kind
    public var text: String

    public init(at: Double, kind: Kind, text: String = "") {
        self.at = at
        self.kind = kind
        self.text = text
    }
}

/// Waiting times derived from the steps; nil when a stage did not happen.
public struct DictationDelays: Equatable, Sendable {
    public var connect: Double?
    public var firstWords: Double?
    public var transcriptAfterRelease: Double?
    public var firstCorrection: Double?
    public var correction: Double?
    /// From the start of recording until the screen was read and described.
    public var screen: Double?
    public var total: Double?

    public init(_ steps: [DictationStep]) {
        func first(_ kind: DictationStep.Kind) -> Double? { steps.first { $0.kind == kind }?.at }
        func last(_ kind: DictationStep.Kind) -> Double? { steps.last { $0.kind == kind }?.at }
        func between(_ from: Double?, _ to: Double?) -> Double? {
            guard let from, let to else { return nil }
            return max(0, to - from)
        }
        let start = first(.recording), release = first(.released)
        connect = between(start, first(.connected))
        firstWords = between(start, first(.hearing))
        transcriptAfterRelease = between(release, first(.transcript))
        firstCorrection = between(first(.sentText), first(.correcting))
        correction = between(first(.sentText), first(.corrected))
        screen = between(start, steps.last { DictationStep.Kind.screenKinds.contains($0.kind) }?.at)
        total = between(release, last(.delivered) ?? [last(.corrected), last(.transcript)].compactMap { $0 }.max() ?? last(.failed))
    }
}

/// What the user sees while a dictation runs.
public struct DictationProgress: Equatable, Sendable {
    public enum Phase: Equatable, Sendable { case recording, transcribing, correcting, finished, failed(String), cancelled }
    public var id: UUID
    public var phase = Phase.recording
    public var started: Date
    public var live: Bool
    public var speechModel: String
    public var textModel: String?
    /// The language the text model translates into, by name; nil when it keeps the spoken language.
    public var translation: String?
    /// The window the user dictates into is read for the text model.
    public var screen = false

    public init(id: UUID, started: Date, live: Bool, speechModel: String, textModel: String? = nil) {
        self.id = id
        self.started = started
        self.live = live
        self.speechModel = speechModel
        self.textModel = textModel
    }

    /// Words the provider will not change on its own.
    public var transcript = ""
    /// Words that may still change.
    public var interim = ""
    public var correction = ""
    /// The microphone in use, when known.
    public var microphone: String?
    /// The newest peak levels in decibels, oldest first.
    public var levels: [Float] = []
    /// Every peak level since the recording started, oldest first.
    public var history: [Float] = []
    public enum Hearing: Equatable, Sendable { case sound, quiet, nothing }
    /// quiet: no voice for a while. nothing: the microphone has sent no sound at all.
    public var hearing = Hearing.sound
    static let levelCount = 100
    static let voice: Float = -45
    static let patience = 2.0
    private var lastVoice: Date?
    private var anySignal = false

    /// Moments something happened in a stage: a voice arrived, text came from a model.
    public var signals: [Signal] = []
    public struct Signal: Equatable, Sendable {
        public var kind: Stage.Kind
        public var at: Date
        public init(kind: Stage.Kind, at: Date) {
            self.kind = kind
            self.at = at
        }
    }
    static let signalSpacing = 0.1
    static let signalLimit = 20_000

    /// One mark per kind every tenth of a second is enough to draw.
    mutating func signal(_ kind: Stage.Kind, _ now: Date) {
        if let last = signals.last(where: { $0.kind == kind }), now.timeIntervalSince(last.at) < Self.signalSpacing { return }
        guard signals.count < Self.signalLimit else { return }
        signals.append(Signal(kind: kind, at: now))
    }

    mutating func hear(_ level: Float, at now: Date) {
        levels.append(level)
        if level >= Self.voice { signal(.record, now) }
        history.append(level)
        if levels.count > Self.levelCount { levels.removeFirst(levels.count - Self.levelCount) }
        if level > -90 { anySignal = true }
        // The wait counts from the first reading, so a slow start is no silence.
        if level >= Self.voice || lastVoice == nil { lastVoice = now }
        let waited = now.timeIntervalSince(lastVoice ?? now) >= Self.patience
        hearing = !waited ? .sound : anySignal ? .quiet : .nothing
    }

    public struct Stage: Equatable, Sendable {
        public enum Kind: Sendable { case record, transcribe, correct, screen }
        public var kind: Kind
        public var start: Date
        public var end: Date?
        /// Its result was not used, because more words came.
        public var dropped = false
    }
    /// Stages overlap: recognition and correction run while the user speaks.
    public var stages: [Stage] = []

    mutating func begin(_ kind: Stage.Kind, _ now: Date) {
        guard !stages.contains(where: { $0.kind == kind && !$0.dropped }) else { return }
        stages.append(.init(kind: kind, start: now))
    }
    mutating func end(_ kind: Stage.Kind?, _ now: Date) {
        for index in stages.indices where stages[index].end == nil && (kind == nil || stages[index].kind == kind) { stages[index].end = now }
    }
    mutating func drop(_ kind: Stage.Kind, _ now: Date) {
        end(kind, now)
        for index in stages.indices where stages[index].kind == kind { stages[index].dropped = true }
    }

    public var active: Bool {
        switch phase {
        case .recording, .transcribing, .correcting: return true
        case .finished, .failed, .cancelled: return false
        }
    }
}

/// Collects steps from any thread. Partial texts are thinned so that a long dictation stays small.
final class TraceRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private let started: Date
    private var stepValues: [DictationStep] = []
    private var progressValue: DictationProgress
    private let onProgress: @Sendable (DictationProgress) -> Void
    private static let partialInterval = 0.25
    private static let partialLimit = 60

    init(progress: DictationProgress, onProgress: @escaping @Sendable (DictationProgress) -> Void) {
        started = progress.started
        progressValue = progress
        progressValue.stages = [.init(kind: .record, start: progress.started)]
        self.onProgress = onProgress
    }

    var steps: [DictationStep] { lock.lock(); defer { lock.unlock() }; return stepValues }
    var progress: DictationProgress { lock.lock(); defer { lock.unlock() }; return progressValue }

    @discardableResult
    func add(_ kind: DictationStep.Kind, _ text: String = "") -> DictationStep? {
        lock.lock(); defer { lock.unlock() }
        let at = Date().timeIntervalSince(started)
        if kind == .hearing || kind == .correcting || kind == .draft {
            let previous = stepValues.filter { $0.kind == kind }
            if let last = previous.last, at - last.at < Self.partialInterval || last.text == text { return nil }
            guard previous.count < Self.partialLimit else { return nil }
        }
        let step = DictationStep(at: at, kind: kind, text: text)
        stepValues.append(step)
        return step
    }

    var elapsed: Double { Date().timeIntervalSince(started) }

    /// Steps recorded elsewhere, with their own times.
    func insert(_ steps: [DictationStep]) {
        lock.lock(); defer { lock.unlock() }
        stepValues = (stepValues + steps).sorted { $0.at < $1.at }
    }

    func update(_ change: (inout DictationProgress) -> Void) {
        lock.lock()
        guard progressValue.active else { lock.unlock(); return }
        var value = progressValue
        change(&value)
        if value.phase != progressValue.phase {
            let now = Date()
            switch value.phase {
            case .recording: break
            case .transcribing: value.end(.record, now); value.begin(.transcribe, now)
            case .correcting: value.end(.record, now); value.end(.transcribe, now); value.begin(.correct, now)
            case .finished, .failed, .cancelled: value.end(nil, now)
            }
        }
        let now = Date()
        if value.transcript != progressValue.transcript || value.interim != progressValue.interim { value.signal(.transcribe, now) }
        if value.correction != progressValue.correction { value.signal(.correct, now) }
        let changed = value != progressValue
        progressValue = value
        // Delivered in order: the callback only hands the value over.
        if changed { onProgress(value) }
        lock.unlock()
    }
}

/// Hands the newest progress to the main thread, however fast it changes.
public final class DictationMonitor: ObservableObject, @unchecked Sendable {
    @Published public private(set) var progress: DictationProgress?
    private let lock = NSLock()
    private var pending: DictationProgress?
    private var scheduled = false
    private var jobs: [WeakJob] = []
    private struct WeakJob { weak var job: VoiceJob? }

    public init() {}

    /// Remembers a running dictation so it can be cancelled from outside the action that started it.
    public func track(_ job: VoiceJob) {
        lock.lock()
        jobs = jobs.filter { $0.job.map(Self.running) ?? false } + [WeakJob(job: job)]
        lock.unlock()
    }

    /// Stops every dictation still recording or processing; nothing is pasted, copied or saved.
    @discardableResult
    public func cancelRunning() -> Bool {
        lock.lock()
        let running = jobs.compactMap(\.job).filter(Self.running)
        jobs = []
        lock.unlock()
        running.forEach { $0.cancel() }
        return !running.isEmpty
    }

    private static func running(_ job: VoiceJob) -> Bool {
        switch job.state {
        case .recording, .processing: return true
        case .finished, .failed: return false
        }
    }

    public func receive(_ value: DictationProgress) {
        lock.lock()
        // A finished dictation must not hide a newer one that is still running.
        if let pending, pending.id != value.id, pending.active, !value.active { lock.unlock(); return }
        pending = value
        let schedule = !scheduled
        scheduled = true
        lock.unlock()
        if schedule { DispatchQueue.main.async { [self] in publish() } }
    }

    private func publish() {
        lock.lock()
        let value = pending
        scheduled = false
        lock.unlock()
        progress = value
    }
}
