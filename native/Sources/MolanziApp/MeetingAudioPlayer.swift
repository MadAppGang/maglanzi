import AVFoundation
import Foundation
import MolanziVoice

/// Plays a meeting's tracks together on the meeting's timeline. One meeting plays at a time.
@MainActor
final class MeetingAudioPlayer: ObservableObject {
    /// The meeting loaded into the player.
    @Published private(set) var meetingID: UUID?
    @Published private(set) var playing = false
    /// Seconds from the start of the meeting.
    @Published private(set) var position: TimeInterval = 0
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var error: String?

    private struct Track {
        let player: AVAudioPlayer
        let offset: TimeInterval
    }
    private var tracks: [Track] = []
    private var timer: Timer?
    /// The device time the playback started at, and the meeting time it started from.
    private var anchor: (device: TimeInterval, time: TimeInterval)?

    func isCurrent(_ id: UUID) -> Bool { meetingID == id }

    func toggle(_ meeting: Meeting, store: MeetingStore) {
        guard load(meeting, store: store) else { return }
        if playing { pause() } else { start(at: position >= duration - 0.05 ? 0 : position) }
    }

    /// Plays from a moment of the meeting.
    func play(_ meeting: Meeting, store: MeetingStore, at time: TimeInterval) {
        guard load(meeting, store: store) else { return }
        start(at: time)
    }

    /// Moves to a moment of the meeting and keeps playing if it was.
    func seek(_ meeting: Meeting, store: MeetingStore, to time: TimeInterval) {
        guard load(meeting, store: store) else { return }
        let time = min(max(0, time), duration)
        if playing { start(at: time) } else { position = time }
    }

    func stop() {
        pause()
        tracks = []
        meetingID = nil
        position = 0
        duration = 0
        error = nil
    }

    private func pause() {
        if let anchor, let clock = tracks.first?.player.deviceCurrentTime {
            position = min(duration, anchor.time + max(0, clock - anchor.device))
        }
        tracks.forEach { $0.player.stop() }
        timer?.invalidate()
        timer = nil
        anchor = nil
        playing = false
    }

    /// Opens the meeting's files unless it is already loaded.
    private func load(_ meeting: Meeting, store: MeetingStore) -> Bool {
        if meetingID == meeting.id { return !tracks.isEmpty }
        stop()
        meetingID = meeting.id
        tracks = meeting.audio.compactMap { track in
            guard let player = try? AVAudioPlayer(contentsOf: store.audioURL(track)) else { return nil }
            player.prepareToPlay()
            return Track(player: player, offset: track.offset)
        }
        guard !tracks.isEmpty else {
            error = "The recording could not be opened."
            return false
        }
        duration = tracks.map { $0.offset + $0.player.duration }.max() ?? 0
        return true
    }

    /// Starts every track at the same device time, each placed by its offset.
    private func start(at time: TimeInterval) {
        pause()
        guard let clock = tracks.first?.player.deviceCurrentTime else { return }
        let time = min(max(0, time), duration)
        let base = clock + 0.05
        for track in tracks {
            let local = time - track.offset
            guard local < track.player.duration else { continue }
            if local >= 0 {
                track.player.currentTime = local
                track.player.play(atTime: base)
            } else {
                track.player.currentTime = 0
                track.player.play(atTime: base - local)
            }
        }
        anchor = (base, time)
        position = time
        playing = true
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        guard let anchor, let clock = tracks.first?.player.deviceCurrentTime else { return }
        position = min(duration, anchor.time + max(0, clock - anchor.device))
        if position >= duration {
            pause()
            position = duration
        }
    }
}
