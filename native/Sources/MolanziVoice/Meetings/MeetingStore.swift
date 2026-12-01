import Foundation

/// Meetings and their recordings on this Mac only, readable by this user only.
@MainActor
public final class MeetingStore: ObservableObject {
    public nonisolated static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Molanzi/meetings.json")
    }

    /// Newest first.
    @Published public private(set) var meetings: [Meeting] = []
    @Published public private(set) var error: String?
    /// The folder that holds every meeting's audio files.
    public let audioFolder: URL
    private let url: URL
    private var loaded = false

    public init(url: URL = MeetingStore.defaultURL) {
        self.url = url
        audioFolder = url.deletingLastPathComponent().appendingPathComponent("meeting-audio")
    }

    public func load() {
        guard !loaded else { return }
        loaded = true
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        do {
            meetings = try JSONDecoder().decode([Meeting].self, from: Data(contentsOf: url)).sorted { $0.start > $1.start }
        } catch {
            // Keep the unreadable file aside so that the next save does not erase it.
            let backup = url.deletingPathExtension().appendingPathExtension("unreadable-\(UUID().uuidString).json")
            do {
                try FileManager.default.moveItem(at: url, to: backup)
                self.error = "The meetings file could not be read. It was kept as " + backup.lastPathComponent + "."
            } catch {
                loaded = false
                self.error = "The meetings file could not be read: " + error.localizedDescription
            }
        }
    }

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
        save(meeting)
    }

    /// An empty note removes it.
    public func setNote(_ id: UUID, note: String) {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var meeting = meeting(id), (meeting.note ?? "") != note else { return }
        meeting.note = note.isEmpty ? nil : note
        save(meeting)
    }

    /// Removes the meeting and its recordings.
    public func remove(_ id: UUID) {
        guard let meeting = meeting(id) else { return }
        for track in meeting.audio { try? FileManager.default.removeItem(at: audioURL(track)) }
        meetings.removeAll { $0.id == id }
        write()
    }

    public func audioURL(_ track: MeetingAudioTrack) -> URL { audioFolder.appendingPathComponent(track.fileName) }

    private func write() {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try JSONEncoder().encode(meetings).write(to: url, options: [.atomic])
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            error = nil
        } catch { self.error = "The meetings could not be saved: " + error.localizedDescription }
    }
}
