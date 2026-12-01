import Foundation

/// One transcribed stretch of one channel.
public struct MeetingSegment: Codable, Equatable, Sendable {
    /// Seconds from the start of the meeting.
    public var start: TimeInterval
    public var end: TimeInterval
    public var speaker: MeetingSpeaker
    public var text: String

    public init(start: TimeInterval, end: TimeInterval, speaker: MeetingSpeaker, text: String) {
        self.start = start
        self.end = end
        self.speaker = speaker
        self.text = text
    }

    /// Keeps segments in the order they were spoken, whichever channel finished transcribing first.
    static func insert(_ segment: MeetingSegment, into segments: inout [MeetingSegment]) {
        let index = segments.firstIndex { $0.start > segment.start } ?? segments.endIndex
        segments.insert(segment, at: index)
    }
}

/// The whole recording of one channel, kept so the meeting can be transcribed again.
public struct MeetingAudioTrack: Codable, Equatable, Sendable {
    public var speaker: MeetingSpeaker
    /// A file in the store's audio folder.
    public var fileName: String
    /// Where the file's first sample lies in the meeting, in seconds.
    public var offset: TimeInterval

    public init(speaker: MeetingSpeaker, fileName: String, offset: TimeInterval) {
        self.speaker = speaker
        self.fileName = fileName
        self.offset = offset
    }
}

public struct Meeting: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var title: String
    public var start: Date
    /// nil while recording, or when the app ended before the recording did.
    public var end: Date?
    /// The app the meeting ran in, when it was noticed.
    public var app: MeetingApp?
    public var event: CalendarEvent?
    public var segments: [MeetingSegment]
    public var note: String?
    public var audio: [MeetingAudioTrack]
    public var speechModel: String
    /// Something the user should know about the transcript, such as a missing channel.
    public var warning: String?

    public init(id: UUID = UUID(), title: String, start: Date, end: Date? = nil, app: MeetingApp? = nil, event: CalendarEvent? = nil,
                segments: [MeetingSegment] = [], note: String? = nil, audio: [MeetingAudioTrack] = [], speechModel: String = "",
                warning: String? = nil) {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
        self.app = app
        self.event = event
        self.segments = segments
        self.note = note
        self.audio = audio
        self.speechModel = speechModel
        self.warning = warning
    }

    /// The event's title, else the app's name.
    public static func title(event: CalendarEvent?, app: MeetingApp?) -> String {
        if let title = event?.title.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        return app.map { "Meeting in " + $0.name } ?? "Meeting"
    }
}
