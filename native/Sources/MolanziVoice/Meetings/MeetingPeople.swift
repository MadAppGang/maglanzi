import Foundation

/// Names of voices, remembered across meetings.
extension MeetingStore {
    public func person(_ id: UUID?) -> Person? { id.flatMap { id in people.first { $0.id == id } } }

    /// The person a voice sounds like without being sure.
    public func suggestion(_ key: String, in meeting: Meeting) -> Person? { person(meeting.voices[key]?.suggestion) }

    /// The person a speaker of the meeting was identified as.
    public func identified(_ key: String, in meeting: Meeting) -> Person? {
        if let voice = meeting.voices[key] { return person(voice.person) }
        return meeting.speakerNames[key].flatMap { name in people.first { Self.same($0.name, name) } }
    }

    /// Changes the details of the person a speaker was identified as, in every meeting. The name of somebody else
    /// means that this speaker is them, and leaves both people as they are.
    public func updateSpeaker(_ id: UUID, key: String, name: String, emails: [String]) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let meeting = meeting(id), !name.isEmpty else { return }
        let person = identified(key, in: meeting)
        if let other = people.first(where: { $0.id != person?.id && Self.same($0.name, name) }) {
            setSpeakerName(id, key: key, name: other.name)
        } else if let person {
            updatePerson(person.id, name: name, emails: emails)
        } else {
            setSpeakerName(id, key: key, name: name, emails: emails)
        }
    }

    /// How many meetings a person was named in.
    public func meetingCount(_ id: UUID) -> Int {
        guard let person = person(id) else { return 0 }
        return meetings.filter { meeting in
            meeting.voices.values.contains { $0.person == id }
                || meeting.speakerNames.contains { meeting.voices[$0.key] == nil && Self.same($0.value, person.name) }
        }.count
    }

    /// Somebody invited to a meeting.
    public struct Invitee: Equatable, Sendable {
        /// The name the user gave them, else the calendar's, else their address.
        public var name: String
        /// Every address of theirs on the invitation.
        public var emails: [String]
        /// Only an address is known.
        public var isNameless: Bool { EmailAddress.normalized(name) != nil }

        public init(name: String, emails: [String]) {
            self.name = name
            self.emails = emails
        }
    }

    /// The people on an invitation, each once even when invited by several addresses.
    public func invitees(_ event: CalendarEvent?) -> [Invitee] {
        guard let event else { return [] }
        var result: [Invitee] = []
        for (index, attendee) in event.attendees.enumerated() where !attendee.isEmpty {
            let saved = event.attendeeEmails.flatMap { $0.indices.contains(index) ? $0[index] : nil } ?? ""
            let email = EmailAddress.normalized(saved) ?? EmailAddress.normalized(attendee)
            let person = people.first { person in email.map(person.emails.contains) ?? false } ?? people.first { Self.same($0.name, attendee) }
            let name = person?.name ?? attendee
            if let known = result.firstIndex(where: { Self.same($0.name, name) }) {
                if let email, !result[known].emails.contains(email) { result[known].emails.append(email) }
            } else {
                result.append(Invitee(name: name, emails: email.map { [$0] } ?? []))
            }
        }
        return result
    }

    /// Names a speaker of the meeting; an empty name brings back the default one. A voice that was told apart is
    /// remembered under the name, and every other meeting is looked through for it. The person also gets the
    /// addresses given here and the ones the invitation lists under their name.
    public func setSpeakerName(_ id: UUID, key: String, name: String, emails: [String] = []) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var meeting = meeting(id) else { return }
        var people = people
        let emails = emails + (invitees(meeting.event).first { Self.same($0.name, name) }?.emails ?? [])
        guard var voice = meeting.voices[key] else {
            if name.isEmpty {
                meeting.speakerNames[key] = nil
                // Lines the user picked out of a side whose voices were not told apart go back to it.
                if meeting.segments.contains(where: { $0.speaker == .them && $0.voice == nil }) {
                    for index in meeting.segments.indices where meeting.segments[index].speakerKey == key { meeting.segments[index].voice = nil }
                }
            } else if emails.isEmpty, EmailAddress.normalized(name) == nil {
                meeting.speakerNames[key] = people.first { Self.same($0.name, name) }?.name ?? name
            } else {
                meeting.speakerNames[key] = Self.contact(name, emails: emails, in: &people).name
            }
            commit(people, [meeting])
            return
        }
        if name.isEmpty, meeting.speakerNames[key] == nil { return }

        let person = name.isEmpty ? nil : Self.contact(name, emails: emails, in: &people)
        if let person, voice.confirmed, voice.person == person.id {
            commit(people, [])
            return
        }
        if let old = voice.person, old != person?.id {
            if voice.confirmed { Self.takeSample(from: old, meeting: id, key: key, in: &people) }
            voice.rejected = voice.rejected.filter { $0 != old } + [old]
        }
        voice.suggestion = nil
        voice.person = person?.id
        voice.confirmed = person != nil
        meeting.speakerNames[key] = person?.name
        if let person {
            Self.giveSample(to: person.id, meeting: meeting, key: key, print: voice.print, in: &people)
            voice.rejected.removeAll { $0 == person.id }
        }
        meeting.voices[key] = voice
        commit(people, [meeting])
    }

    /// Whether all lines of the segment's speaker belong to one person, as far as anybody knows. The other side of a
    /// transcript whose voices were not told apart can be several people.
    public static func coversOnePerson(_ segment: MeetingSegment, in meeting: Meeting) -> Bool {
        segment.speaker == .me || segment.voice != nil
    }

    /// Says who is heard in one line and leaves the speaker's other lines alone. The line joins the other lines of that
    /// person, or becomes a voice of its own.
    public func setLineSpeaker(_ id: UUID, segment: MeetingSegment, name: String, emails: [String] = []) {
        var name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var meeting = meeting(id), !name.isEmpty, segment.speaker == .them,
              let line = meeting.segments.firstIndex(of: segment) else { return }
        if let email = EmailAddress.normalized(name) {
            name = people.first { $0.emails.contains(email) }?.name ?? EmailAddress.suggestedName(email)
        }
        let them = meeting.segments.filter { $0.speaker == .them }
        if let same = them.first(where: { Self.same(meeting.speakerNames[$0.speakerKey] ?? "", name) }) {
            guard same.speakerKey != segment.speakerKey else { return }
            meeting.segments[line].voice = same.voice
            save(meeting)
        } else {
            meeting.segments[line].voice = (them.compactMap(\.voice).max() ?? 1) + 1
            save(meeting)
            setSpeakerName(id, key: meeting.segments[line].speakerKey, name: name, emails: emails)
        }
    }

    /// The user says the voice is not the suggested person.
    public func rejectSuggestion(_ id: UUID, key: String) {
        guard var meeting = meeting(id), let person = meeting.voices[key]?.suggestion else { return }
        meeting.voices[key]?.suggestion = nil
        meeting.voices[key]?.rejected.append(person)
        commit(people, [meeting])
    }

    /// Changes a person's name in every meeting, and their addresses. The name of somebody else joins the two.
    public func updatePerson(_ id: UUID, name: String, emails: [String]) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var people = people
        guard !name.isEmpty, let index = people.firstIndex(where: { $0.id == id }) else { return }
        let emails = EmailAddress.unique(emails), old = people[index].name
        guard old != name || people[index].emails != emails else { return }
        let other = people.first { $0.id != id && Self.same($0.name, name) }
        people[index].name = name
        people[index].emails = emails
        people[index].updated = Date()
        if let other {
            for sample in other.samples { people[index].add(sample) }
            people.removeAll { $0.id == other.id }
        }
        Self.give(emails + (other?.emails ?? []), to: id, in: &people)
        var changed: [Meeting] = []
        for var meeting in meetings {
            let before = meeting
            for (key, var voice) in meeting.voices {
                if let other {
                    if voice.person == other.id { voice.person = id }
                    if voice.suggestion == other.id { voice.suggestion = id }
                    voice.rejected.removeAll { $0 == other.id }
                }
                if voice.person == id { meeting.speakerNames[key] = name }
                meeting.voices[key] = voice
            }
            // A speaker whose voice was not told apart is known by name only.
            for (key, given) in meeting.speakerNames where meeting.voices[key] == nil && Self.same(given, old) {
                meeting.speakerNames[key] = name
            }
            if meeting != before { changed.append(meeting) }
        }
        commit(people, changed)
    }

    /// Deletes a person with their voice and addresses. Names filled in by its sound go with it; names the user gave stay as text.
    public func forgetPerson(_ id: UUID) {
        guard person(id) != nil else { return }
        var changed: [Meeting] = []
        for var meeting in meetings {
            let before = meeting
            for (key, var voice) in meeting.voices {
                if voice.person == id {
                    if !voice.confirmed { meeting.speakerNames[key] = nil }
                    voice.person = nil
                }
                if voice.suggestion == id { voice.suggestion = nil }
                voice.rejected.removeAll { $0 == id }
                meeting.voices[key] = voice
            }
            if meeting != before { changed.append(meeting) }
        }
        commit(people.filter { $0.id != id }, changed)
    }

    // MARK: Recognizing

    /// Fills in who the voices nobody confirmed belong to.
    static func recognize(_ meeting: Meeting, people: [Person]) -> Meeting {
        var meeting = meeting
        // A name without a person was typed by the user and stays.
        let open = meeting.voices.filter { key, voice in
            !voice.confirmed && (voice.person != nil || (meeting.speakerNames[key] ?? "").isEmpty)
        }
        guard !open.isEmpty else { return meeting }
        let taken = Set(meeting.voices.values.filter(\.confirmed).compactMap(\.person))
        let matches = VoiceMatcher.match(open, people: people, taken: taken)
        for key in open.keys {
            var person: UUID?, suggestion: UUID?
            switch matches[key] {
            case .sure(let id): person = id
            case .maybe(let id): suggestion = id
            case nil: break
            }
            meeting.voices[key]?.person = person
            meeting.voices[key]?.suggestion = suggestion
            meeting.speakerNames[key] = person.flatMap { id in people.first { $0.id == id }?.name }
        }
        return meeting
    }

    /// Replaces the transcript with one whose voices were told apart. The names the user gave follow their voices, which
    /// may be numbered differently now.
    func saveVoices(_ prints: [String: VoicePrint], in meeting: Meeting) {
        var meeting = meeting
        var people = people
        let old = meeting.voices, oldNames = meeting.speakerNames
        meeting.voices = prints.mapValues { MeetingVoice(print: $0) }
        meeting.speakerNames = oldNames.filter { $0.key == MeetingSpeaker.me.rawValue }
        // A name given to the whole other side fits a voice only when there is one.
        let them = MeetingSpeaker.them.rawValue
        if old.isEmpty, let name = oldNames[them], !oldNames.keys.contains(where: { $0.hasPrefix(them + "-") }), Set(meeting.segments.filter { $0.speaker == .them }.map(\.speakerKey)) == [them] {
            meeting.speakerNames[them] = name
            if let print = prints[them] {
                let person = Self.contact(name, emails: [], in: &people)
                Self.giveSample(to: person.id, meeting: meeting, key: them, print: print, in: &people)
                meeting.speakerNames[them] = person.name
                meeting.voices[them]?.person = person.id
                meeting.voices[them]?.confirmed = true
            }
        }
        for (key, voice) in old where voice.confirmed {
            if let person = voice.person { Self.takeSample(from: person, meeting: meeting.id, key: key, in: &people, keepsPerson: true) }
        }
        for (key, voice) in old.sorted(by: { $0.key < $1.key }) where voice.confirmed || !voice.rejected.isEmpty {
            let scores = prints.compactMap { next, print -> (key: String, score: Float)? in
                guard print.model == voice.print.model, meeting.voices[next]?.confirmed == false,
                      let score = VoicePrint.similarity(print.values, voice.print.values), score >= VoiceMatcher.sure else { return nil }
                return (next, score)
            }
            guard let target = scores.max(by: { $0.score < $1.score })?.key, let print = prints[target] else {
                // The voice is gone from this transcript; what the user said about it still counts.
                if voice.confirmed, let person = voice.person {
                    Self.giveSample(to: person, meeting: meeting, key: key, print: voice.print, in: &people)
                }
                continue
            }
            meeting.voices[target]?.rejected = voice.rejected
            guard voice.confirmed else { continue }
            meeting.voices[target]?.confirmed = true
            meeting.voices[target]?.person = voice.person
            meeting.speakerNames[target] = oldNames[key]
            if let person = voice.person { Self.giveSample(to: person, meeting: meeting, key: target, print: print, in: &people) }
        }
        commit(people, [meeting])
    }

    /// Makes the voiceprints again that were not made the way they are now, from the kept recordings, and looks for the
    /// people in every meeting with the new ones. Voices whose recording is gone keep theirs.
    public func refreshVoices() async {
        guard let printer = voicePrinter else { return }
        let outdated = meetings.filter { $0.end != nil && $0.voices.values.contains { $0.print.model != printer.model } }.map(\.id)
        for id in outdated {
            try? await perform(id, .identifyingSpeakers) { [weak self] in
                guard let self, let old = self.meeting(id), let track = old.audio.first(where: { $0.speaker == .them }),
                      FileManager.default.fileExists(atPath: self.audioURL(track).path) else { return }
                let lines = old.segments.filter { $0.speaker == .them }
                let prints = try await Self.voiceprints(lines, of: self.audioURL(track), offset: track.offset, printer)
                guard var meeting = self.meeting(id), meeting.segments == old.segments else { return }
                var people = self.people
                for (key, voice) in meeting.voices where voice.print.model != printer.model {
                    if let print = prints[key] {
                        meeting.voices[key]?.print = print
                        if voice.confirmed, let person = voice.person { Self.giveSample(to: person, meeting: meeting, key: key, print: print, in: &people) }
                        continue
                    }
                    // Nothing but silence was heard of it. What the user said about it stays.
                    meeting.voices[key] = nil
                    if voice.confirmed, let person = voice.person {
                        Self.takeSample(from: person, meeting: id, key: key, in: &people, keepsPerson: true)
                    } else if voice.person != nil { meeting.speakerNames[key] = nil }
                }
                self.commit(people, [meeting])
            }
        }
    }

    /// Saves people and meetings, then looks for the people in every meeting again. A speaker named by an address gets
    /// the name of the person it belongs to.
    private func commit(_ people: [Person], _ changed: [Meeting]) {
        savePeople(people)
        let changes = Dictionary(uniqueKeysWithValues: changed.map { ($0.id, $0) })
        replace(meetings.map { meeting in
            var meeting = changes[meeting.id] ?? meeting
            meeting.speakerNames = meeting.speakerNames.mapValues { name in
                guard let email = EmailAddress.normalized(name) else { return name }
                return people.first { $0.emails.contains(email) }?.name ?? name
            }
            return Self.recognize(meeting, people: people)
        })
    }

    private static func same(_ a: String, _ b: String) -> Bool { a.localizedCaseInsensitiveCompare(b) == .orderedSame }

    /// The person with this name or address, added when there is none, with the addresses given to them.
    private static func contact(_ name: String, emails: [String], in people: inout [Person]) -> Person {
        let address = EmailAddress.normalized(name)
        let name = address.map(EmailAddress.suggestedName) ?? name
        let owner = people.first { person in address.map(person.emails.contains) ?? false } ?? people.first { same($0.name, name) }
        let person = owner ?? Person(name: name)
        if owner == nil { people.append(person) }
        give(emails + (address.map { [$0] } ?? []), to: person.id, in: &people)
        return people.first { $0.id == person.id } ?? person
    }

    /// Adds addresses to a person and takes them from everybody else.
    private static func give(_ emails: [String], to id: UUID, in people: inout [Person]) {
        let emails = EmailAddress.unique(emails)
        for index in people.indices {
            let all = people[index].id == id ? EmailAddress.unique(people[index].emails + emails)
                : people[index].emails.filter { !emails.contains($0) }
            guard all != people[index].emails else { continue }
            people[index].emails = all
            people[index].updated = Date()
        }
        people.removeAll { $0.id != id && $0.samples.isEmpty && $0.emails.isEmpty }
    }

    private static func giveSample(to id: UUID, meeting: Meeting, key: String, print: VoicePrint, in people: inout [Person]) {
        guard let index = people.firstIndex(where: { $0.id == id }) else { return }
        people[index].add(Person.Sample(meeting: meeting.id, speakerKey: key, recorded: meeting.start, print: print))
    }

    /// A person whose last sample goes and who has no address is nobody the user named.
    private static func takeSample(from id: UUID, meeting: UUID, key: String, in people: inout [Person], keepsPerson: Bool = false) {
        guard let index = people.firstIndex(where: { $0.id == id }) else { return }
        people[index].remove(meeting: meeting, speakerKey: key)
        if people[index].samples.isEmpty, people[index].emails.isEmpty, !keepsPerson { people.remove(at: index) }
    }
}
