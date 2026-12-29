import Foundation

/// One transcribed stretch of one channel.
public struct MeetingSegment: Codable, Equatable, Sendable {
    /// Seconds from the start of the meeting.
    public var start: TimeInterval
    public var end: TimeInterval
    public var speaker: MeetingSpeaker
    public var text: String
    /// The voice within the channel, counted from 1, when speakers were identified; nil otherwise.
    public var voice: Int?

    public init(start: TimeInterval, end: TimeInterval, speaker: MeetingSpeaker, text: String, voice: Int? = nil) {
        self.start = start
        self.end = end
        self.speaker = speaker
        self.text = text
        self.voice = voice
    }

    /// Names the speaker for `Meeting.speakerNames`: "me", "them", or "them-2" for a second voice.
    public var speakerKey: String {
        guard let voice, voice > 1 else { return speaker.rawValue }
        return speaker.rawValue + "-" + String(voice)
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
    /// The loudness across the whole track, about 400 values from 0 to 255; empty until measured.
    public var peaks: [UInt8]
    /// Seconds; 0 until measured.
    public var duration: TimeInterval

    public init(speaker: MeetingSpeaker, fileName: String, offset: TimeInterval, peaks: [UInt8] = [], duration: TimeInterval = 0) {
        self.speaker = speaker
        self.fileName = fileName
        self.offset = offset
        self.peaks = peaks
        self.duration = duration
    }

    private enum CodingKeys: String, CodingKey { case speaker, fileName, offset, peaks, duration }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        speaker = try values.decode(MeetingSpeaker.self, forKey: .speaker)
        fileName = try values.decode(String.self, forKey: .fileName)
        offset = try values.decode(TimeInterval.self, forKey: .offset)
        peaks = try values.decodeIfPresent([UInt8].self, forKey: .peaks) ?? []
        duration = try values.decodeIfPresent(TimeInterval.self, forKey: .duration) ?? 0
    }
}

/// What a text model made of a meeting.
public struct MeetingSummary: Codable, Equatable, Sendable {
    public var title: String
    public var overview: String
    public var topics: [String]
    public var outcomes: [String]
    public var actionItems: [String]
    /// The text model that wrote it.
    public var model: String
    public var created: Date

    public init(title: String, overview: String, topics: [String] = [], outcomes: [String] = [], actionItems: [String] = [],
                model: String = "", created: Date = Date()) {
        self.title = title
        self.overview = overview
        self.topics = topics
        self.outcomes = outcomes
        self.actionItems = actionItems
        self.model = model
        self.created = created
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
    public var summary: MeetingSummary?
    /// Names of speakers, given by the user or found by their voice, by `MeetingSegment.speakerKey`.
    public var speakerNames: [String: String]
    /// The voices told apart on the other side, by `MeetingSegment.speakerKey`; one with too little speech is missing.
    public var voices: [String: MeetingVoice]
    /// The user renamed the meeting, so a summary leaves the title alone.
    public var titleEdited: Bool

    public init(id: UUID = UUID(), title: String, start: Date, end: Date? = nil, app: MeetingApp? = nil, event: CalendarEvent? = nil,
                segments: [MeetingSegment] = [], note: String? = nil, audio: [MeetingAudioTrack] = [], speechModel: String = "",
                warning: String? = nil, summary: MeetingSummary? = nil, speakerNames: [String: String] = [:], voices: [String: MeetingVoice] = [:],
                titleEdited: Bool = false) {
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
        self.summary = summary
        self.speakerNames = speakerNames
        self.voices = voices
        self.titleEdited = titleEdited
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, start, end, app, event, segments, note, audio, speechModel, warning, summary, speakerNames, voices, titleEdited
    }

    /// Meetings saved before a field existed read it as its default.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        start = try values.decode(Date.self, forKey: .start)
        end = try values.decodeIfPresent(Date.self, forKey: .end)
        app = try values.decodeIfPresent(MeetingApp.self, forKey: .app)
        event = try values.decodeIfPresent(CalendarEvent.self, forKey: .event)
        segments = try values.decodeIfPresent([MeetingSegment].self, forKey: .segments) ?? []
        note = try values.decodeIfPresent(String.self, forKey: .note)
        audio = try values.decodeIfPresent([MeetingAudioTrack].self, forKey: .audio) ?? []
        speechModel = try values.decodeIfPresent(String.self, forKey: .speechModel) ?? ""
        warning = try values.decodeIfPresent(String.self, forKey: .warning)
        summary = try? values.decodeIfPresent(MeetingSummary.self, forKey: .summary)
        speakerNames = try values.decodeIfPresent([String: String].self, forKey: .speakerNames) ?? [:]
        voices = try values.decodeIfPresent([String: MeetingVoice].self, forKey: .voices) ?? [:]
        titleEdited = try values.decodeIfPresent(Bool.self, forKey: .titleEdited) ?? false
    }

    /// The event's title, else the app's name.
    public static func title(event: CalendarEvent?, app: MeetingApp?) -> String {
        if let title = event?.title.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty { return title }
        return app.map { "Meeting in " + $0.name } ?? "Meeting"
    }

    /// The name shown for a segment's speaker: its name when it has one, else "Me", "Person 1" for a voice told apart, or "Them".
    public func displayName(_ segment: MeetingSegment) -> String {
        if let name = speakerNames[segment.speakerKey]?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        if segment.speaker == .me { return "Me" }
        return segment.voice.map { "Person " + String($0) } ?? "Them"
    }
}
