import AVFoundation
import Foundation
import MolanziVoice

/// The moment being played. Apart from the player, so that only what shows the time is redrawn as it runs.
@MainActor
final class MeetingAudioClock: ObservableObject {
    /// Seconds from the start of the meeting.
    @Published fileprivate(set) var position: TimeInterval = 0
}

/// Plays a meeting's tracks together on the meeting's timeline. One meeting plays at a time.
@MainActor
final class MeetingAudioPlayer: ObservableObject {
    /// What was asked to play.
    enum Target: Equatable {
        case meeting
        /// One stretch of one side.
        case fragment(MeetingSegment)
    }

    /// The meeting that plays or was played last.
    @Published private(set) var meetingID: UUID?
    @Published private(set) var target = Target.meeting
    @Published private(set) var playing = false
    /// Opening or searching the recording takes long enough to say so.
    @Published private(set) var loading = false
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var error: String?
    /// The transcript lines being heard, by index.
    @Published private(set) var lines: Set<Int> = []
    let clock = MeetingAudioClock()

    private let deck = MeetingAudioDeck()
    private var segments: [MeetingSegment] = []
    private var timer: Timer?
    /// The fragment being played ends here.
    private var end: TimeInterval?
    /// The system's uptime when the sound started, and the meeting time it started from.
    private var anchor: (uptime: TimeInterval, time: TimeInterval)?
    /// Counts requests; the answer to an older one is ignored.
    private var request = 0

    /// Shorter waits pass without an indicator.
    private static let quietWait: Duration = .milliseconds(150)

    /// A single fragment plays, or is about to, rather than the meeting.
    var playsFragment: Bool { (playing || loading) && target != .meeting }

    func isCurrent(_ id: UUID) -> Bool { meetingID == id }

    func plays(_ segment: MeetingSegment, of id: UUID) -> Bool { isCurrent(id) && playing && target == .fragment(segment) }

    func loads(_ segment: MeetingSegment, of id: UUID) -> Bool { isCurrent(id) && loading && target == .fragment(segment) }

    func toggle(_ meeting: Meeting, store: MeetingStore) {
        if isCurrent(meeting.id), playing || loading { pause(); return }
        let position = isCurrent(meeting.id) ? clock.position : 0
        start(meeting, store: store, at: duration > 0 && position >= duration - 0.05 ? 0 : position)
    }

    /// Plays from a moment of the meeting.
    func play(_ meeting: Meeting, store: MeetingStore, at time: TimeInterval) { start(meeting, store: store, at: time) }

    /// Plays one stretch of one side alone, so that a voice can be told by ear.
    func play(_ segment: MeetingSegment, of meeting: Meeting, store: MeetingStore) {
        start(meeting, store: store, at: segment.start, target: .fragment(segment))
    }

    func stopFragment() { if playsFragment { pause() } }

    /// Moves to a moment of the meeting and keeps playing if it was.
    func seek(_ meeting: Meeting, store: MeetingStore, to time: TimeInterval) {
        let time = max(0, time)
        if isCurrent(meeting.id), playing || loading { start(meeting, store: store, at: time); return }
        show(meeting)
        clock.position = time
    }

    /// Stops and forgets the position. The files stay open, so playing again is quick.
    func stop() {
        pause()
        meetingID = nil
        clock.position = 0
        duration = 0
        error = nil
    }

    /// Closes the files.
    func close() {
        stop()
        deck.close()
    }

    private func pause() {
        request += 1
        if let anchor { clock.position = min(duration, now(anchor)) }
        halt()
        deck.stop()
    }

    /// The state of a player that is silent.
    private func halt() {
        timer?.invalidate()
        timer = nil
        anchor = nil
        end = nil
        if playing { playing = false }
        if loading { loading = false }
        if !lines.isEmpty { lines = [] }
    }

    private func show(_ meeting: Meeting) {
        guard meetingID != meeting.id else { return }
        pause()
        meetingID = meeting.id
        duration = MeetingCenter.audioLength(meeting)
        clock.position = 0
        error = nil
    }

    private func start(_ meeting: Meeting, store: MeetingStore, at time: TimeInterval, target: Target = .meeting) {
        show(meeting)
        halt()
        request += 1
        let request = request
        self.target = target
        segments = meeting.segments
        error = nil
        clock.position = max(0, time)
        var only: MeetingAudioDeck.Fragment?
        if case .fragment(let segment) = target {
            only = MeetingAudioDeck.Fragment(speaker: segment.speaker, end: max(segment.end, segment.start + 0.5))
        }
        let fragment = only
        let files = meeting.audio.map { MeetingAudioDeck.File(url: store.audioURL($0), speaker: $0.speaker, offset: $0.offset) }
        Task {
            try? await Task.sleep(for: Self.quietWait)
            if self.request == request, !self.playing, self.error == nil { self.loading = true }
        }
        Task {
            let started = await deck.play(files, of: meeting.id, at: time, only: fragment)
            guard self.request == request else { return }
            self.loading = false
            guard let started else {
                self.error = "The recording could not be opened."
                return
            }
            self.duration = started.duration
            self.end = started.end
            self.anchor = (started.uptime, started.time)
            self.playing = true
            self.tick()
            let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        }
    }

    private func now(_ anchor: (uptime: TimeInterval, time: TimeInterval)) -> TimeInterval {
        anchor.time + max(0, ProcessInfo.processInfo.systemUptime - anchor.uptime)
    }

    private func tick() {
        guard let anchor else { return }
        let position = min(duration, now(anchor))
        clock.position = position
        if position >= end ?? duration {
            pause()
            return
        }
        let heard = Self.lines(at: position, in: segments, target: target)
        if heard != lines { lines = heard }
    }

    nonisolated static func lines(at position: TimeInterval, in segments: [MeetingSegment], target: Target) -> Set<Int> {
        if case .fragment(let segment) = target { return Set(segments.firstIndex(of: segment).map { [$0] } ?? []) }
        return Set(segments.indices.filter { segments[$0].start <= position && position < segments[$0].end })
    }
}

/// Holds the open recordings. Opening one and moving to a moment of it takes up to a few tenths of a second for a long
/// meeting, so all of it happens on a queue of its own.
final class MeetingAudioDeck: @unchecked Sendable {
    struct File: Sendable {
        let url: URL
        let speaker: MeetingSpeaker
        let offset: TimeInterval
    }

    /// One side up to a moment of the meeting.
    struct Fragment: Sendable {
        let speaker: MeetingSpeaker
        let end: TimeInterval
    }

    struct Start: Sendable {
        let uptime: TimeInterval
        let time: TimeInterval
        /// Where a fragment ends.
        let end: TimeInterval?
        let duration: TimeInterval
    }

    private struct Track {
        let speaker: MeetingSpeaker
        let player: AVAudioPlayer
        let offset: TimeInterval
    }

    /// Recordings kept open.
    static let mostOpen = 3

    private let queue = DispatchQueue(label: "com.madappgang.molanzi.meeting-playback", qos: .userInitiated)
    /// Everything below is used on the queue only. The one played last is at the end.
    private var open: [(id: UUID, tracks: [Track])] = []
    private var active: [Track] = []
    private let lock = NSLock()
    private var latest = 0

    private func next() -> Int { lock.withLock { latest += 1; return latest } }
    private func isLatest(_ number: Int) -> Bool { lock.withLock { latest == number } }

    /// Starts every track at the same device time, each placed by its offset. A fragment plays one side only, from its first
    /// sound to its last. nil when nothing can be opened, or when something else was asked for meanwhile.
    func play(_ files: [File], of id: UUID, at time: TimeInterval, only fragment: Fragment?) async -> Start? {
        let number = next()
        return await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.isLatest(number) ? self.start(files, id, time, fragment, number) : nil)
            }
        }
    }

    func stop() {
        _ = next()
        queue.async { self.silence() }
    }

    func close() {
        _ = next()
        queue.async {
            self.silence()
            self.open = []
        }
    }

    private func silence() {
        active.forEach { $0.player.pause() }
        active = []
    }

    private func tracks(_ files: [File], _ id: UUID) -> [Track] {
        if let index = open.firstIndex(where: { $0.id == id }) {
            let entry = open.remove(at: index)
            open.append(entry)
            return entry.tracks
        }
        let tracks = files.compactMap { file -> Track? in
            guard let player = try? AVAudioPlayer(contentsOf: file.url) else { return nil }
            player.prepareToPlay()
            return Track(speaker: file.speaker, player: player, offset: file.offset)
        }
        guard !tracks.isEmpty else { return [] }
        open = Array((open + [(id, tracks)]).suffix(Self.mostOpen))
        return tracks
    }

    private func start(_ files: [File], _ id: UUID, _ time: TimeInterval, _ fragment: Fragment?, _ number: Int) -> Start? {
        silence()
        let tracks = tracks(files, id)
        let duration = tracks.map { $0.offset + $0.player.duration }.max() ?? 0
        var time = min(max(0, time), duration), end = fragment?.end
        if let fragment, fragment.end > time, let file = files.first(where: { $0.speaker == fragment.speaker }) {
            let sound = MeetingSound.trimmed(file.url, max(0, time - file.offset)...max(0, fragment.end - file.offset))
            time = sound.lowerBound + file.offset
            end = sound.upperBound + file.offset
        }
        // A side that stays silent is not worth searching.
        let wanted = tracks.filter { (fragment == nil || $0.speaker == fragment?.speaker) && time - $0.offset < $0.player.duration }
        for track in wanted {
            track.player.volume = 1
            track.player.currentTime = max(0, time - track.offset)
            track.player.prepareToPlay()
        }
        guard isLatest(number), let clock = (wanted.first ?? tracks.first)?.player.deviceCurrentTime else { return nil }
        let uptime = ProcessInfo.processInfo.systemUptime
        let delay = 0.05
        for track in wanted { track.player.play(atTime: clock + delay + max(0, track.offset - time)) }
        active = wanted
        return Start(uptime: uptime + delay, time: time, end: end, duration: duration)
    }
}
