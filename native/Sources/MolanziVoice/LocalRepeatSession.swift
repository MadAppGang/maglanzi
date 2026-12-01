import Foundation

/// Shows words while the user speaks with a model that only takes finished recordings: what was said so far is
/// transcribed again and again. A long recording is cut at quiet moments, so that each pass stays short.
final class LocalRepeatSession: LiveTranscribing, @unchecked Sendable {
    struct Timing: Sendable {
        /// Seconds of new audio that start another pass; a slow model waits for as long as its last pass took.
        var step = 0.6
        /// Seconds after which a quiet moment ends the part.
        var part = 20.0
    }
    static let bytesPerSecond = 32_000
    /// Quieter audio holds no words.
    static let silence: Float = 0.004

    var onUpdate: (@Sendable (LiveUpdate) -> Void)?
    private let prepare: @Sendable () async throws -> Void
    private let transcribe: @Sendable (Data) async throws -> String
    private let timing: Timing
    private let lock = NSLock()
    private var audio = Data()
    private var closing = false
    private var cancelled = false
    private var loop: Task<Void, Error>?
    private var pass: (end: Int, task: Task<String, Error>)?
    private var settled: [String] = []
    private var partStart = 0
    private var latest = (end: 0, text: "")

    init(timing: Timing = Timing(), prepare: @escaping @Sendable () async throws -> Void = {},
         transcribe: @escaping @Sendable (Data) async throws -> String) {
        self.timing = timing
        self.prepare = prepare
        self.transcribe = transcribe
    }

    func start() {
        lock.withLock {
            guard loop == nil else { return }
            loop = Task { [weak self] in try await self?.run() }
        }
    }

    func send(_ pcm: Data) { lock.withLock { audio.append(pcm) } }

    func cancel() {
        let tasks = lock.withLock { () -> (Task<Void, Error>?, Task<String, Error>?) in
            closing = true
            cancelled = true
            return (loop, pass?.task)
        }
        tasks.0?.cancel()
        tasks.1?.cancel()
    }

    func finish() async throws -> String {
        let (task, running) = lock.withLock { () -> (Task<Void, Error>?, Task<String, Error>?) in
            closing = true
            // A pass that already holds every word is waited for; any other is dropped.
            let complete = pass.map { !Self.hasVoice(audio[$0.end...]) } ?? true
            return (loop, complete ? nil : pass?.task)
        }
        running?.cancel()
        guard let task else { throw CancellationError() }
        return try await withTaskCancellationHandler {
            try await task.value
            if lock.withLock({ cancelled }) { throw CancellationError() }
            let (rest, known) = lock.withLock { () -> (Data, String?) in
                let covered = latest.end > partStart && !Self.hasVoice(audio[latest.end...])
                return (Data(audio[partStart...]), covered ? latest.text : nil)
            }
            if let known { return Self.join(lock.withLock { settled } + [known]) }
            let last = Self.hasVoice(rest) ? try await transcribe(rest) : ""
            return Self.join(lock.withLock { settled } + [last])
        } onCancel: { self.cancel() }
    }

    private func run() async throws {
        try await prepare()
        onUpdate?(.connected)
        var wait = timing.step
        while !lock.withLock({ closing }) {
            try Task.checkCancellation()
            let (part, end, start, fresh) = lock.withLock { (Data(audio[partStart...]), audio.count, partStart, audio.count - max(latest.end, partStart)) }
            guard Double(fresh) >= wait * Double(Self.bytesPerSecond), Self.hasVoice(part) else {
                try await Task.sleep(nanoseconds: 30_000_000)
                continue
            }
            let began = Date()
            guard let text = await attempt(part, end) else { return }
            lock.withLock { latest = (end, text) }
            publish(text)
            wait = max(timing.step, Date().timeIntervalSince(began))
            if part.count >= Int(timing.part * Double(Self.bytesPerSecond)), let cut = Self.quietMoment(part) {
                guard let first = await attempt(Data(part.prefix(cut)), end) else { return }
                lock.withLock {
                    settled.append(first)
                    partStart = start + cut
                    latest = (partStart, "")
                }
            }
        }
    }

    /// nil when the pass was dropped or failed; the final pass reports a lasting failure.
    private func attempt(_ part: Data, _ end: Int) async -> String? {
        let task = lock.withLock { () -> Task<String, Error>? in
            guard !closing else { return nil }
            let task = Task { [transcribe] in try await transcribe(part) }
            pass = (end, task)
            return task
        }
        defer { lock.withLock { pass = nil } }
        return try? await task?.value
    }

    private func publish(_ text: String) {
        let before = Self.join(lock.withLock { settled })
        onUpdate?(.heard(text: before, interim: text.trimmingCharacters(in: .whitespacesAndNewlines)))
    }

    static func join(_ parts: [String]) -> String {
        parts.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    static func hasVoice<D: DataProtocol>(_ pcm: D) -> Bool { Wave.floats(Data(pcm)).contains { abs($0) >= silence } }

    /// The middle of the quietest fifth of a second in the second half, but not at its very end.
    static func quietMoment(_ pcm: Data) -> Int? {
        let samples = Wave.floats(pcm)
        let width = 3_200
        var best: (at: Int, energy: Float)?
        var at = samples.count / 2
        while at + width <= samples.count - 8_000 {
            let energy = samples[at..<at + width].reduce(Float(0)) { $0 + $1 * $1 }
            if best == nil || energy < best!.energy { best = (at, energy) }
            at += width / 4
        }
        return best.map { ($0.at + width / 2) * 2 }
    }
}
