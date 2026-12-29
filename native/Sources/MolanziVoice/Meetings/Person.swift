import Foundation

/// Someone the user named in a meeting, with their voice and the addresses they are invited by.
public struct Person: Codable, Equatable, Identifiable, Sendable {
    /// One voice of one meeting that the user said belongs to this person.
    public struct Sample: Codable, Equatable, Sendable {
        public var meeting: UUID
        public var speakerKey: String
        public var recorded: Date
        public var print: VoicePrint
    }

    public var id: UUID
    /// Unique among people, ignoring case.
    public var name: String
    /// Lower-case addresses; each belongs to one person.
    public var emails: [String]
    public var updated: Date
    public var samples: [Sample]

    /// Older samples make room for newer ones, since voices and microphones change.
    static let mostSamples = 10

    public init(id: UUID = UUID(), name: String, emails: [String] = [], updated: Date = Date(), samples: [Sample] = []) {
        self.id = id
        self.name = name
        self.emails = emails
        self.updated = updated
        self.samples = samples
    }

    /// People saved without addresses have none.
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        emails = try values.decodeIfPresent([String].self, forKey: .emails) ?? []
        updated = try values.decode(Date.self, forKey: .updated)
        samples = try values.decode([Sample].self, forKey: .samples)
    }

    mutating func add(_ sample: Sample) {
        remove(meeting: sample.meeting, speakerKey: sample.speakerKey)
        samples.append(sample)
        samples = Array(samples.sorted { $0.recorded < $1.recorded }.suffix(Self.mostSamples))
        updated = Date()
    }

    mutating func remove(meeting: UUID, speakerKey: String) {
        samples.removeAll { $0.meeting == meeting && $0.speakerKey == speakerKey }
        updated = Date()
    }

    /// The middle of the samples one model made; nil without any.
    func voice(_ model: String) -> [Float]? {
        let values = samples.filter { $0.print.model == model }.map(\.print.values)
        guard var sum = values.first else { return nil }
        for next in values.dropFirst() where next.count == sum.count { sum = zip(sum, next).map(+) }
        return VoicePrint.normalized(sum)
    }
}

/// A voice told apart in a meeting, and who it belongs to.
public struct MeetingVoice: Codable, Equatable, Sendable {
    public var print: VoicePrint
    /// The person it was named after, by the user or by its sound.
    public var person: UUID?
    /// The user said who it is.
    public var confirmed: Bool
    /// Sounds like this person, but not surely.
    public var suggestion: UUID?
    /// People the user said it is not.
    public var rejected: [UUID]

    public init(print: VoicePrint, person: UUID? = nil, confirmed: Bool = false, suggestion: UUID? = nil, rejected: [UUID] = []) {
        self.print = print
        self.person = person
        self.confirmed = confirmed
        self.suggestion = suggestion
        self.rejected = rejected
    }
}

/// Decides who the voices of one meeting belong to.
enum VoiceMatcher {
    /// In real meetings the same person scored 0.64 and more between meetings, and different people 0.51 and less.
    static let sure: Float = 0.6
    static let maybe: Float = 0.45
    /// How far ahead of the next person the best one has to be.
    static let lead: Float = 0.08

    enum Match: Equatable { case sure(UUID), maybe(UUID) }

    /// `taken` are people already named in the meeting; a second voice like theirs is only a suggestion.
    static func match(_ voices: [String: MeetingVoice], people: [Person], taken: Set<UUID> = []) -> [String: Match] {
        var best: [(key: String, person: UUID, score: Float, clear: Bool)] = []
        for (key, voice) in voices {
            let scores = people.filter { !voice.rejected.contains($0.id) }.compactMap { person -> (UUID, Float)? in
                guard let saved = person.voice(voice.print.model),
                      let score = VoicePrint.similarity(voice.print.values, saved) else { return nil }
                return (person.id, score)
            }.sorted { $0.1 > $1.1 }
            guard let first = scores.first, first.1 >= maybe else { continue }
            let ahead = scores.count < 2 || first.1 - scores[1].1 >= lead
            best.append((key, first.0, first.1, first.1 >= sure && ahead))
        }
        var result: [String: Match] = [:]
        var taken = taken
        for entry in best.sorted(by: { ($0.score, $1.key) > ($1.score, $0.key) }) {
            if entry.clear, taken.insert(entry.person).inserted {
                result[entry.key] = .sure(entry.person)
            } else {
                result[entry.key] = .maybe(entry.person)
            }
        }
        return result
    }
}
