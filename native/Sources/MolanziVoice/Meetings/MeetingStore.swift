import Foundation

/// Something the store is doing with one meeting, with its progress.
public struct MeetingWork: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case transcribing, identifyingSpeakers, summarizing, compressing }
    public var kind: Kind
    /// Finished steps out of `total`; `total` is 0 while the steps are not yet known.
    public var done: Int
    public var total: Int

    public init(kind: Kind, done: Int = 0, total: Int = 0) {
        self.kind = kind
        self.done = done
        self.total = total
    }
}

/// Meetings and their recordings on this Mac only, readable by this user only.
@MainActor
public final class MeetingStore: ObservableObject {
    public nonisolated static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Molanzi/meetings.json")
    }

    /// Newest first.
    @Published public private(set) var meetings: [Meeting] = []
    /// Everyone the user named, with their voices; by name.
    @Published public private(set) var people: [Person] = []
    @Published public private(set) var error: String?
    /// What runs for each meeting right now.
    @Published public private(set) var work: [UUID: MeetingWork] = [:]
    /// Recordings are converted to compact audio after a meeting ends; tests turn it off.
    var compactsAudio = true
    /// Makes the voiceprints that recognize people; nil leaves voices numbered.
    var voicePrinter: VoicePrinting? = CoreMLVoicePrinter.bundled
    /// The folder that holds every meeting's audio files.
    public let audioFolder: URL
    private let url: URL
    private let peopleURL: URL
    private var loaded = false
    private var tasks: [UUID: Task<Void, Error>] = [:]
    private var compactionLoop: Task<Void, Never>?
    private var compacting: (id: UUID, task: Task<Void, Never>)?
    /// Files that could not be converted in this session, so the loop does not try them again.
    private var uncompactable: Set<String> = []

    public init(url: URL = MeetingStore.defaultURL) {
        self.url = url
        audioFolder = url.deletingLastPathComponent().appendingPathComponent("meeting-audio")
        peopleURL = url.deletingLastPathComponent().appendingPathComponent("people.json")
    }

    public func load() {
        guard !loaded else { return }
        loaded = true
        guard let savedPeople = read([Person].self, peopleURL, name: "people"), let saved = read([Meeting].self, url, name: "meetings") else {
            loaded = false
            return
        }
        people = savedPeople
        meetings = saved.sorted { $0.start > $1.start }
        recoverInterrupted()
        compactAudio()
    }

    /// The list in a file, empty when there is none yet. An unreadable file is kept aside so that the next save does not
    /// erase it; nil when that fails too.
    private func read<Item: Decodable>(_ type: [Item].Type, _ file: URL, name: String) -> [Item]? {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        do { return try JSONDecoder().decode(type, from: Data(contentsOf: file)) } catch {
            let backup = file.deletingPathExtension().appendingPathExtension("unreadable-\(UUID().uuidString).json")
            do {
                try FileManager.default.moveItem(at: file, to: backup)
                self.error = "The \(name) file could not be read. It was kept as " + backup.lastPathComponent + "."
                return []
            } catch {
                self.error = "The \(name) file could not be read: " + error.localizedDescription
                return nil
            }
        }
    }

    /// Meetings still marked as recording when the app starts were cut off by a quit or a crash. Their audio files
    /// were written as the call went on, so they are attached and the meeting is closed, ready to be transcribed again.
    private func recoverInterrupted() {
        var changed = false
        for index in meetings.indices where meetings[index].end == nil {
            var meeting = meetings[index]
            var tracks: [MeetingAudioTrack] = []
            for speaker in MeetingSpeaker.allCases {
                let fileName = meeting.id.uuidString + "-" + speaker.rawValue + ".wav"
                guard let bytes = try? WaveFileWriter.repair(audioFolder.appendingPathComponent(fileName)), bytes > 0 else { continue }
                tracks.append(MeetingAudioTrack(speaker: speaker, fileName: fileName, offset: 0,
                                                duration: Double(bytes) / MeetingAudioFormat.bytesPerSecond))
            }
            if meeting.audio.isEmpty { meeting.audio = tracks }
            let length = meeting.audio.map(\.duration).max() ?? 0
            meeting.end = meeting.start + length
            meeting.warning = Self.interrupted
            meetings[index] = meeting
            changed = true
        }
        if changed { write() }
    }

    static let interrupted = "Molanzi stopped during this recording, so its transcript may be incomplete. Transcribe it again for the whole call."

    /// Adds a meeting or replaces the one with the same id.
    public func save(_ meeting: Meeting) {
        load()
        guard loaded else { return }
        meetings.removeAll { $0.id == meeting.id }
        meetings.insert(meeting, at: meetings.firstIndex { $0.start < meeting.start } ?? meetings.endIndex)
        write()
    }

    public func meeting(_ id: UUID) -> Meeting? { meetings.first { $0.id == id } }

    public func rename(_ id: UUID, title: String) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, var meeting = meeting(id), meeting.title != title else { return }
        meeting.title = title
        meeting.titleEdited = true
        save(meeting)
    }

    /// An empty note removes it.
    public func setNote(_ id: UUID, note: String) {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var meeting = meeting(id), (meeting.note ?? "") != note else { return }
        meeting.note = note.isEmpty ? nil : note
        save(meeting)
    }

    /// The name of the segment's speaker when it has one, else "Me", "Person 1" for a voice told apart, or "Them".
    public func displayName(_ segment: MeetingSegment, in meeting: Meeting) -> String {
        meeting.displayName(segment)
    }

    /// Stops what runs for the meeting; an earlier transcript or summary stays.
    public func cancelWork(_ id: UUID) {
        tasks[id]?.cancel()
        if compacting?.id == id {
            compactionLoop?.cancel()
            compacting?.task.cancel()
        }
    }

    /// Removes the meeting and its recordings.
    public func remove(_ id: UUID) {
        guard let meeting = meeting(id) else { return }
        tasks[id]?.cancel()
        for track in meeting.audio { try? FileManager.default.removeItem(at: audioURL(track)) }
        meetings.removeAll { $0.id == id }
        write()
    }

    public func audioURL(_ track: MeetingAudioTrack) -> URL { audioFolder.appendingPathComponent(track.fileName) }

    // MARK: Work

    /// Runs one job for a meeting, shown in `work[id]` until it ends. A conversion of the same meeting finishes first.
    func perform(_ id: UUID, _ kind: MeetingWork.Kind, _ body: @escaping @MainActor () async throws -> Void) async throws {
        while let running = compacting, running.id == id { await running.task.value }
        guard work[id] == nil else { throw MeetingError.busy }
        work[id] = MeetingWork(kind: kind)
        let task = Task { @MainActor in try await body() }
        tasks[id] = task
        defer {
            tasks[id] = nil
            work[id] = nil
            compactAudio()
        }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    func report(_ id: UUID, _ kind: MeetingWork.Kind, done: Int, total: Int) {
        guard work[id]?.kind == kind else { return }
        work[id] = MeetingWork(kind: kind, done: done, total: total)
    }

    // MARK: Compact audio

    /// Converts the WAV recordings of finished meetings to AAC, one file at a time, in the background.
    func compactAudio() {
        guard compactsAudio, compactionLoop == nil else { return }
        compactionLoop = Task { [weak self] in
            await self?.runCompaction()
            self?.compactionLoop = nil
        }
    }

    private func runCompaction() async {
        while !Task.isCancelled, let next = nextWaveTrack() {
            let id = next.0, track = next.1
            let task = Task { [weak self] () -> Void in
                await self?.compact(track, of: id)
                // Cleared before the task ends, so whoever awaits it finds the meeting free when it resumes.
                self?.compacting = nil
                self?.work[id] = nil
            }
            compacting = (id, task)
            await task.value
        }
    }

    /// The next recording to convert; marks its meeting as busy.
    private func nextWaveTrack() -> (UUID, MeetingAudioTrack)? {
        for meeting in meetings where meeting.end != nil && work[meeting.id] == nil {
            let waves = meeting.audio.filter { $0.fileName.lowercased().hasSuffix(".wav") && !uncompactable.contains($0.fileName) }
            guard let track = waves.first(where: { FileManager.default.fileExists(atPath: audioURL($0).path) }) else { continue }
            let done = meeting.audio.count - waves.count
            work[meeting.id] = MeetingWork(kind: .compressing, done: done, total: meeting.audio.count)
            return (meeting.id, track)
        }
        return nil
    }

    private func compact(_ track: MeetingAudioTrack, of id: UUID) async {
        let source = audioURL(track)
        let name = (track.fileName as NSString).deletingPathExtension + "." + MeetingAudioFile.compactExtension
        let target = audioFolder.appendingPathComponent(name)
        let result = await Task.detached(priority: .utility) { () -> Result<MeetingAudioCompaction, Error> in
            Result { try MeetingAudioCompaction.convert(source, to: target) }
        }.value
        guard case .success(let compaction) = result, !Task.isCancelled,
              var meeting = meeting(id), let index = meeting.audio.firstIndex(where: { $0.fileName == track.fileName }) else {
            uncompactable.insert(track.fileName)
            if case .success = result { try? FileManager.default.removeItem(at: target) }
            return
        }
        meeting.audio[index].fileName = name
        meeting.audio[index].peaks = compaction.peaks
        meeting.audio[index].duration = compaction.duration
        save(meeting)
        guard error == nil else {
            // The meetings file still names the WAV; keep it.
            uncompactable.insert(track.fileName)
            return
        }
        try? FileManager.default.removeItem(at: source)
    }

    /// Replaces every meeting at once.
    func replace(_ all: [Meeting]) {
        guard loaded, all != meetings else { return }
        meetings = all
        write()
    }

    func savePeople(_ all: [Person]) {
        load()
        let all = all.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        guard loaded, all != people else { return }
        people = all
        write(people, to: peopleURL, name: "people")
    }

    private func write() { write(meetings, to: url, name: "meetings") }

    private func write<Item: Encodable>(_ items: [Item], to file: URL, name: String) {
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(items).write(to: file, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            error = nil
        } catch { self.error = "The \(name) could not be saved: " + error.localizedDescription }
    }
}
