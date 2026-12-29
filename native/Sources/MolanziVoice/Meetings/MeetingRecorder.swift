import AVFoundation
import Foundation
import MolanziCore

/// What a running meeting shows while it records.
public struct MeetingProgress: Equatable, Sendable {
    public var elapsed: TimeInterval = 0
    /// The loudness of the latest audio per channel, from 0 to 1.
    public var levels: [MeetingSpeaker: Float] = [:]
    /// Pieces that could not be transcribed.
    public var failures = 0
    public var lastFailure: String?
    /// A channel that is missing or stopped, such as the Mac's sound without permission.
    public var warning: String?
}

public enum MeetingEnd: Equatable, Sendable {
    /// The user stopped it.
    case stopped
    /// The meeting app left and everything went quiet.
    case automatic
    /// Another call began, which is recorded as a meeting of its own.
    case nextCall
}

/// One channel of a running meeting: written to disk whole, cut into pieces that go to the transcription queue.
/// Audio arrives on audio threads, so a lock guards the state.
final class MeetingChannel: @unchecked Sendable {
    let speaker: MeetingSpeaker
    let fileName: String
    private let lock = NSLock()
    private let writer: WaveFileWriter
    private let start: Date
    private let queue: AsyncStream<MeetingChunk>.Continuation
    private var chunker: MeetingChunker
    private var level: Float = 0
    private var heard = false
    private var closed = false
    private var writeError: Error?
    private var written = 0
    private var sounded = false
    /// Streams the channel to a live model for the text shown while recording.
    private let live: LiveTranscribing?

    init(speaker: MeetingSpeaker, folder: URL, meeting: UUID, start: Date, queue: AsyncStream<MeetingChunk>.Continuation,
         live: LiveTranscribing? = nil) throws {
        self.speaker = speaker
        self.live = live
        self.start = start
        self.queue = queue
        fileName = meeting.uuidString + "-" + speaker.rawValue + ".wav"
        writer = try WaveFileWriter(url: folder.appendingPathComponent(fileName))
        chunker = MeetingChunker(speaker: speaker, threshold: MeetingChunker.threshold(speaker))
    }

    func accept(_ pcm: Data) {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        do {
            try writer.append(pcm)
            written += pcm.count
        } catch { writeError = writeError ?? error }
        live?.send(pcm)
        level = MeetingAudioFormat.rms(pcm)
        if level >= chunker.threshold { heard = true }
        if level > 0 { sounded = true }
        for chunk in chunker.append(pcm, at: Date().timeIntervalSince(start)) { queue.yield(chunk) }
    }

    /// The latest level, and whether anything above silence arrived since the last reading.
    func read() -> (level: Float, heard: Bool, writeError: Error?) {
        lock.lock(); defer { lock.unlock() }
        defer { heard = false }
        return (level, heard, writeError)
    }

    /// Nothing but zeros for a while. Even a quiet room makes a working microphone send some noise.
    var isDead: Bool {
        lock.lock(); defer { lock.unlock() }
        return !sounded && Double(written) >= Self.deadSeconds * MeetingAudioFormat.bytesPerSecond
    }
    static let deadSeconds = 5.0

    /// Queues the last piece. Returns the channel's place in the meeting, or nil when it recorded nothing.
    func finish() -> MeetingAudioTrack? {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return nil }
        closed = true
        live?.cancel()
        if let chunk = chunker.finish() { queue.yield(chunk) }
        try? writer.close()
        guard let origin = chunker.origin else {
            try? FileManager.default.removeItem(at: writer.url)
            return nil
        }
        return MeetingAudioTrack(speaker: speaker, fileName: fileName, offset: origin, duration: Double(written) / MeetingAudioFormat.bytesPerSecond)
    }
}

/// The latest words a live model heard on one side of a running meeting.
public struct MeetingLiveText: Equatable, Sendable {
    public var text: String
    public var at: Date

    public init(text: String, at: Date) {
        self.text = text
        self.at = at
    }

    static let length = 400

    /// The end of a growing transcript, starting at a word.
    static func tail(_ text: String) -> String {
        let words = text.split(whereSeparator: \.isWhitespace)
        var kept: [Substring] = []
        var count = 0
        for word in words.reversed() {
            count += word.count + 1
            if count > length, !kept.isEmpty { break }
            kept.append(word)
        }
        return kept.reversed().joined(separator: " ")
    }
}

/// Records a meeting as two channels, the microphone ("me") and the Mac's sound ("them"), never mixed,
/// and transcribes them piece by piece while it runs.
@MainActor
public final class MeetingRecorder: ObservableObject {
    /// The meeting being recorded, with its segments so far; nil when idle.
    @Published public private(set) var meeting: Meeting?
    @Published public private(set) var progress = MeetingProgress()
    /// Stopped, and the last pieces are being transcribed.
    @Published public private(set) var isFinishing = false
    /// What each side said most recently, streamed by a live model while recording; empty without one.
    @Published public private(set) var live: [MeetingSpeaker: MeetingLiveText] = [:]
    /// Called once per meeting, with its final state, after it was saved.
    public var onFinish: ((Meeting, MeetingEnd) -> Void)?
    /// Called when a call was left for another one, with the meeting that ended and why the next could not be recorded, if so.
    public var onNextCall: ((Meeting, Error?) -> Void)?

    public static let tick: TimeInterval = 0.5
    private let store: MeetingStore
    private let detector: MeetingDetector?
    private let makeMicrophone: () -> MeetingAudioSource
    private let makeSystemAudio: () -> MeetingAudioSource
    private let presence: (MeetingApp?) -> MeetingPresence
    private var makeLive: (() -> LiveTranscribing)?
    private let fixedLive: (() -> LiveTranscribing)?
    private let checksPermission: Bool
    private var sources: [MeetingAudioSource] = []
    private var channels: [MeetingChannel] = []
    private var queue: AsyncStream<MeetingChunk>.Continuation?
    private var worker: Task<Void, Never>?
    /// Pieces that could not be transcribed, per meeting, also after it stopped.
    private var failures: [UUID: (count: Int, last: String?)] = [:]
    private var timer: Timer?
    private var policy: MeetingEndPolicy?
    /// Starts another recording like the running one.
    private var startAgain: ((MeetingApp?) async throws -> Void)?

    /// With a detector, the recorder keeps it from offering a recording meanwhile and learns when the meeting app leaves.
    public convenience init(store: MeetingStore, detector: MeetingDetector? = nil) {
        self.init(store: store, detector: detector, microphone: { MeetingMicrophone() }, systemAudio: { SystemAudioTap() },
                  presence: { detector?.presence(of: $0) ?? MeetingPresence(usesMicrophone: nil, isRunning: true) }, checksPermission: true)
    }

    init(store: MeetingStore, detector: MeetingDetector?, microphone: @escaping () -> MeetingAudioSource,
         systemAudio: @escaping () -> MeetingAudioSource, presence: @escaping (MeetingApp?) -> MeetingPresence, checksPermission: Bool,
         live: (() -> LiveTranscribing)? = nil) {
        fixedLive = live
        self.store = store
        self.detector = detector
        makeMicrophone = microphone
        makeSystemAudio = systemAudio
        self.presence = presence
        self.checksPermission = checksPermission
    }

    public var isRecording: Bool { meeting != nil && !isFinishing }

    /// Starts recording. Throws when the microphone cannot record; a missing system channel only sets a warning.
    public func start(preset: DictationPreset, app: MeetingApp? = nil, event: CalendarEvent? = nil, title: String? = nil) async throws {
        let spoken = SpokenLanguages.apply(preset)
        let backend = UnifiedVoiceBackend()
        makeLive = LiveDialects.make(spoken).map { dialect in
            { LiveSession(dialect: dialect) { try backend.requireKey(spoken.speechProvider, spoken) } }
        }
        try await start(transcriber: PresetTranscriber(preset: preset), speechModel: MeetingSpeech.modelName(preset), app: app, event: event, title: title)
        startAgain = { [weak self] app in try await self?.start(preset: preset, app: app) }
    }

    /// Gives the running meeting its calendar event when it was found after the recording started.
    public func attach(_ event: CalendarEvent) {
        guard var current = meeting, current.event == nil else { return }
        current.event = event
        if !current.titleEdited, current.title == Meeting.title(event: nil, app: current.app) {
            current.title = Meeting.title(event: event, app: current.app)
        }
        meeting = current
        store.save(current)
    }

    func start(transcriber: MeetingTranscribing, speechModel: String, app: MeetingApp?, event: CalendarEvent?, title: String?) async throws {
        guard meeting == nil else { throw MeetingError.alreadyRecording }
        if checksPermission { try await Self.allowMicrophone() }
        guard meeting == nil else { throw MeetingError.alreadyRecording }
        let id = UUID()
        let start = Date()
        let (stream, queue) = AsyncStream<MeetingChunk>.makeStream()

        let me = try MeetingChannel(speaker: .me, folder: store.audioFolder, meeting: id, start: start, queue: queue, live: liveSession(.me))
        let microphone = makeMicrophone()
        do { try connect(microphone, to: me) } catch {
            microphone.stop()
            _ = me.finish()
            queue.finish()
            throw error
        }
        sources = [microphone]
        channels = [me]
        var warning: String?
        let system = makeSystemAudio()
        do {
            let them = try MeetingChannel(speaker: .them, folder: store.audioFolder, meeting: id, start: start, queue: queue, live: liveSession(.them))
            do { try connect(system, to: them) } catch {
                system.stop()
                _ = them.finish()
                throw error
            }
            sources.append(system)
            channels.append(them)
        } catch { warning = error.localizedDescription }

        self.queue = queue
        let limit = max(1, transcriber.maximumConcurrency)
        worker = Task { [weak self] in
            // Pieces of both channels arrive together, so one at a time would fall behind the call.
            await withTaskGroup(of: Void.self) { group in
                var running = 0
                for await chunk in stream {
                    if running >= limit { await group.next(); running -= 1 }
                    group.addTask {
                        do {
                            guard let segment = try await MeetingTranscription.segment(chunk, transcriber) else { return }
                            await self?.add(segment, to: id)
                        } catch { await self?.failed(error, in: id) }
                    }
                    running += 1
                }
            }
        }

        let resolvedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? Meeting.title(event: event, app: app)
        let meeting = Meeting(id: id, title: resolvedTitle, start: start, app: app, event: event, speechModel: speechModel, warning: warning)
        self.meeting = meeting
        progress = MeetingProgress(warning: warning)
        policy = MeetingEndPolicy(start: start, app: app)
        startAgain = { [weak self] app in
            try await self?.start(transcriber: transcriber, speechModel: speechModel, app: app, event: nil, title: nil)
        }
        store.save(meeting)
        detector?.setOwnRecording(true)
        detector?.accept()

        let timer = Timer(timeInterval: Self.tick, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tickNow() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Stops recording, waits for the last pieces, saves and returns the meeting.
    @discardableResult
    public func stop() async -> Meeting? { await finish(.stopped) }

    /// Ends the running meeting and records from here on as a new one, in the given app or the same one.
    public func nextCall(in app: MeetingApp? = nil) async {
        guard let left = meeting, !isFinishing, let startAgain else { return }
        // Frees the recorder before its first wait, so the next call loses no time to the transcription of the last.
        let finishing = Task { await finish(.nextCall) }
        while meeting?.id == left.id { await Task.yield() }
        var failure: Error?
        do { try await startAgain(app ?? left.app) } catch { failure = error }
        onNextCall?(store.meeting(left.id) ?? left, failure)
        _ = await finishing.value
    }

    private func liveSession(_ speaker: MeetingSpeaker) -> LiveTranscribing? {
        guard let session = (makeLive ?? fixedLive)?() else { return nil }
        session.onUpdate = { [weak self] update in
            guard case .heard(let text, let interim) = update else { return }
            let said = MeetingLiveText.tail(text + (interim.isEmpty ? "" : " " + interim))
            Task { @MainActor in
                guard let self, self.meeting != nil, !said.isEmpty else { return }
                self.live[speaker] = MeetingLiveText(text: said, at: Date())
            }
        }
        session.start()
        return session
    }

    private func connect(_ source: MeetingAudioSource, to channel: MeetingChannel) throws {
        source.onAudio = { [channel] pcm in channel.accept(pcm) }
        source.onFailure = { [weak self] error in
            Task { @MainActor in self?.progress.warning = error.localizedDescription }
        }
        try source.start()
    }

    private func tickNow() {
        guard let meeting, !isFinishing else { return }
        let now = Date()
        progress.elapsed = now.timeIntervalSince(meeting.start)
        var heard: [MeetingSpeaker: Bool] = [:]
        for channel in channels {
            let reading = channel.read()
            progress.levels[channel.speaker] = reading.level
            heard[channel.speaker] = reading.heard
            if let error = reading.writeError, progress.warning == nil {
                progress.warning = "The recording could not be written to disk: " + error.localizedDescription
            }
        }
        let dead = channels.contains { $0.speaker == .me && $0.isDead }
        if dead, progress.warning == nil { progress.warning = Self.deadMicrophone }
        if !dead, progress.warning == Self.deadMicrophone { progress.warning = nil }
        let signal = MeetingEndPolicy.Signal(heardMe: heard[.me] ?? false, heardThem: heard[.them] ?? false, presence: presence(meeting.app))
        switch policy?.tick(now, signal) {
        case .over: Task { await finish(.automatic) }
        case .nextCall(let app): Task { await nextCall(in: app) }
        case .goesOn, nil: break
        }
    }

    static let deadMicrophone = "Your microphone sends no sound, so your side is not recorded. Check that it is not muted and that the right input is chosen in System Settings > Sound."

    /// Pieces of a stopped meeting keep arriving while it finishes, so they go to the store.
    private func add(_ segment: MeetingSegment, to id: UUID) {
        if var current = meeting, current.id == id {
            MeetingSegment.insert(segment, into: &current.segments)
            meeting = current
        } else if var stored = store.meeting(id) {
            MeetingSegment.insert(segment, into: &stored.segments)
            store.save(stored)
        }
    }

    private func failed(_ error: Error, in id: UUID) {
        failures[id, default: (0, nil)].count += 1
        failures[id]?.last = error.localizedDescription
        guard meeting?.id == id else { return }
        progress.failures += 1
        progress.lastFailure = error.localizedDescription
    }

    /// Stops the audio and frees the recorder at once; the pieces still being transcribed finish in the background,
    /// shown as work on the stopped meeting, and the returned meeting is complete.
    private func finish(_ end: MeetingEnd) async -> Meeting? {
        guard var stopped = meeting, !isFinishing else { return nil }
        isFinishing = true
        timer?.invalidate()
        timer = nil
        let stoppedAt = Date()
        sources.forEach { $0.stop() }
        sources = []
        let tracks = channels.compactMap { $0.finish() }
        channels = []
        queue?.finish()
        queue = nil
        let pending = worker
        worker = nil
        let warning = progress.warning

        stopped.end = stoppedAt
        stopped.audio = tracks
        store.save(stopped)
        meeting = nil
        live = [:]
        makeLive = nil
        isFinishing = false
        policy = nil
        startAgain = nil
        detector?.setOwnRecording(false)

        let id = stopped.id
        if let pending {
            try? await store.perform(id, .transcribing) {
                await withTaskCancellationHandler { await pending.value } onCancel: { pending.cancel() }
            }
        }
        guard var final = store.meeting(id) else { return nil }
        let failed = failures.removeValue(forKey: id)
        let length = stoppedAt.timeIntervalSince(final.start)
        let warnings = [warning, failed.map { MeetingError.transcriptionFailed($0.last ?? "").localizedDescription },
                        Self.lengthWarning(tracks, meetingLength: length)]
        final.warning = warnings.compactMap { $0 }.joined(separator: " ").nilIfEmpty
        store.save(final)
        store.compactAudio()
        onFinish?(final, end)
        return final
    }

    /// A channel noticeably longer than the meeting was recorded at the wrong speed. Meetings of a few seconds are
    /// left alone, since buffering alone can make up a large part of them.
    static func lengthWarning(_ tracks: [MeetingAudioTrack], meetingLength: TimeInterval) -> String? {
        guard meetingLength >= 10 else { return nil }
        let long = tracks.filter { $0.duration > meetingLength * 1.15 }
        guard !long.isEmpty else { return nil }
        let names = long.map { $0.speaker == .me ? "your microphone" : "the other participants" }.joined(separator: " and ")
        return "The recording of " + names + " is longer than the meeting, so it may play at the wrong speed and its transcript may be wrong."
    }

    /// Asks for the microphone the first time; throws when the user refused.
    private static func allowMicrophone() async throws {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return
        case .notDetermined:
            guard await AVCaptureDevice.requestAccess(for: .audio) else { throw MeetingError.microphoneDenied }
        default: throw MeetingError.microphoneDenied
        }
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
