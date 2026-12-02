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

    init(speaker: MeetingSpeaker, folder: URL, meeting: UUID, start: Date, queue: AsyncStream<MeetingChunk>.Continuation) throws {
        self.speaker = speaker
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
        level = MeetingAudioFormat.rms(pcm)
        if level >= chunker.threshold { heard = true }
        for chunk in chunker.append(pcm, at: Date().timeIntervalSince(start)) { queue.yield(chunk) }
    }

    /// The latest level, and whether anything above silence arrived since the last reading.
    func read() -> (level: Float, heard: Bool, writeError: Error?) {
        lock.lock(); defer { lock.unlock() }
        defer { heard = false }
        return (level, heard, writeError)
    }

    /// Queues the last piece. Returns the channel's place in the meeting, or nil when it recorded nothing.
    func finish() -> MeetingAudioTrack? {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return nil }
        closed = true
        if let chunk = chunker.finish() { queue.yield(chunk) }
        try? writer.close()
        guard let origin = chunker.origin else {
            try? FileManager.default.removeItem(at: writer.url)
            return nil
        }
        return MeetingAudioTrack(speaker: speaker, fileName: fileName, offset: origin, duration: Double(written) / MeetingAudioFormat.bytesPerSecond)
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
    /// Called once per meeting, with its final state, after it was saved.
    public var onFinish: ((Meeting, MeetingEnd) -> Void)?

    public static let tick: TimeInterval = 0.5
    private let store: MeetingStore
    private let detector: MeetingDetector?
    private let makeMicrophone: () -> MeetingAudioSource
    private let makeSystemAudio: () -> MeetingAudioSource
    private let presence: (MeetingApp?) -> MeetingPresence
    private let checksPermission: Bool
    private var sources: [MeetingAudioSource] = []
    private var channels: [MeetingChannel] = []
    private var queue: AsyncStream<MeetingChunk>.Continuation?
    private var worker: Task<Void, Never>?
    private var timer: Timer?
    private var policy: MeetingEndPolicy?

    /// With a detector, the recorder keeps it from offering a recording meanwhile and learns when the meeting app leaves.
    public convenience init(store: MeetingStore, detector: MeetingDetector? = nil) {
        self.init(store: store, detector: detector, microphone: { MeetingMicrophone() }, systemAudio: { SystemAudioTap() },
                  presence: { detector?.presence(of: $0) ?? MeetingPresence(usesMicrophone: nil, isRunning: true) }, checksPermission: true)
    }

    init(store: MeetingStore, detector: MeetingDetector?, microphone: @escaping () -> MeetingAudioSource,
         systemAudio: @escaping () -> MeetingAudioSource, presence: @escaping (MeetingApp?) -> MeetingPresence, checksPermission: Bool) {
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
        try await start(transcriber: PresetTranscriber(preset: preset), speechModel: MeetingSpeech.modelName(preset), app: app, event: event, title: title)
    }

    func start(transcriber: MeetingTranscribing, speechModel: String, app: MeetingApp?, event: CalendarEvent?, title: String?) async throws {
        guard meeting == nil else { throw MeetingError.alreadyRecording }
        if checksPermission { try await Self.allowMicrophone() }
        guard meeting == nil else { throw MeetingError.alreadyRecording }
        let id = UUID()
        let start = Date()
        let (stream, queue) = AsyncStream<MeetingChunk>.makeStream()

        let me = try MeetingChannel(speaker: .me, folder: store.audioFolder, meeting: id, start: start, queue: queue)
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
            let them = try MeetingChannel(speaker: .them, folder: store.audioFolder, meeting: id, start: start, queue: queue)
            do { try connect(system, to: them) } catch {
                system.stop()
                _ = them.finish()
                throw error
            }
            sources.append(system)
            channels.append(them)
        } catch { warning = error.localizedDescription }

        self.queue = queue
        worker = Task { [weak self] in
            for await chunk in stream {
                do {
                    guard let segment = try await MeetingTranscription.segment(chunk, transcriber) else { continue }
                    self?.add(segment)
                } catch { self?.failed(error) }
            }
        }

        let resolvedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? Meeting.title(event: event, app: app)
        let meeting = Meeting(id: id, title: resolvedTitle, start: start, app: app, event: event, speechModel: speechModel, warning: warning)
        self.meeting = meeting
        progress = MeetingProgress(warning: warning)
        policy = MeetingEndPolicy(start: start)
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
        let signal = MeetingEndPolicy.Signal(heardMe: heard[.me] ?? false, heardThem: heard[.them] ?? false, presence: presence(meeting.app))
        if policy?.tick(now, signal) == true { Task { await finish(.automatic) } }
    }

    private func add(_ segment: MeetingSegment) {
        guard var current = meeting else { return }
        MeetingSegment.insert(segment, into: &current.segments)
        meeting = current
    }

    private func failed(_ error: Error) {
        progress.failures += 1
        progress.lastFailure = error.localizedDescription
    }

    private func finish(_ end: MeetingEnd) async -> Meeting? {
        guard meeting != nil, !isFinishing else { return nil }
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
        await worker?.value
        worker = nil

        guard var final = meeting else { return nil }
        final.end = stoppedAt
        final.audio = tracks
        let length = stoppedAt.timeIntervalSince(final.start)
        let warnings = [progress.warning, progress.failures > 0 ? MeetingError.transcriptionFailed(progress.lastFailure ?? "").localizedDescription : nil,
                        Self.lengthWarning(tracks, meetingLength: length)]
        final.warning = warnings.compactMap { $0 }.joined(separator: " ").nilIfEmpty
        store.save(final)
        store.compactAudio()
        meeting = nil
        isFinishing = false
        policy = nil
        detector?.setOwnRecording(false)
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
