import CoreML
import XCTest
import MolanziCore
@testable import MolanziVoice

/// Gives the voices of a track the voiceprints it was made with, in the order of their keys.
private struct FakePrinter: VoicePrinting {
    var model = "fake"
    var values: [[Float]]
    func voiceprints(_ voices: [[[Float]]]) async throws -> [[Float]] { Array(values.prefix(voices.count)) }
}

private struct BrokenPrinter: VoicePrinting {
    struct Failure: LocalizedError { var errorDescription: String? { "No room." } }
    let model = "fake"
    func voiceprints(_ voices: [[[Float]]]) async throws -> [[Float]] { throw Failure() }
}

/// Two voices of the other side, 4 s each.
private struct TwoVoices: MeetingDiarizing {
    func words(_ file: URL, identifySpeakers: Bool) async throws -> [DiarizedWord] {
        [DiarizedWord(text: "Hello there.", start: 0, end: 4, speaker: identifySpeakers ? "a" : nil),
         DiarizedWord(text: "Hi.", start: 4, end: 8, speaker: identifySpeakers ? "b" : nil)]
    }
}

private struct OneVoice: MeetingDiarizing {
    func words(_ file: URL, identifySpeakers: Bool) async throws -> [DiarizedWord] {
        [DiarizedWord(text: "Hello there.", start: 0, end: 4, speaker: identifySpeakers ? "a" : nil)]
    }
}

private struct FixedPrinter: VoicePrinting {
    let model = "fixed"
    let values: [Float]
    func voiceprints(_ voices: [[[Float]]]) async throws -> [[Float]] { voices.map { _ in values } }
}

@MainActor
final class MeetingPeopleTests: XCTestCase {
    private var folder: URL!
    private let ann: [Float] = [1, 0, 0, 0], bob: [Float] = [0, 1, 0, 0], carl: [Float] = [0, 0, 1, 0]

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-people-\(UUID().uuidString)")
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: folder) }

    private func store() -> MeetingStore {
        let store = MeetingStore(url: folder.appendingPathComponent("meetings.json"))
        store.compactsAudio = false
        return store
    }

    /// At `score` from `voice`, away from the other voices.
    private func near(_ voice: [Float], _ score: Float) -> [Float] {
        voice.map { $0 * score }.dropLast() + [(1 - score * score).squareRoot()]
    }

    private func print(_ values: [Float]) -> VoicePrint { VoicePrint(model: "fake", seconds: 10, values: values) }

    @discardableResult
    private func meeting(_ store: MeetingStore, day: Double, _ voices: [String: [Float]]) -> UUID {
        let segments = voices.keys.sorted().enumerated().map { index, key in
            MeetingSegment(start: Double(index), end: Double(index) + 1, speaker: .them, text: key, voice: Int(key.dropFirst(5)) ?? 1)
        }
        let meeting = Meeting(title: "Day \(day)", start: Date(timeIntervalSince1970: day * 86_400), end: Date(timeIntervalSince1970: day * 86_400 + 60),
                              segments: segments, voices: voices.mapValues { MeetingVoice(print: print($0)) })
        store.save(meeting)
        return meeting.id
    }

    private func names(_ store: MeetingStore, _ id: UUID) -> [String: String] { store.meeting(id)?.speakerNames ?? [:] }

    func testNamingAVoiceOnceNamesItInOtherMeetings() throws {
        let store = store()
        let first = meeting(store, day: 1, ["them": ann, "them-2": bob])
        let second = meeting(store, day: 2, ["them": carl, "them-2": near(ann, 0.8)])
        store.setSpeakerName(first, key: "them", name: " Ann ")
        XCTAssertEqual(store.people.map(\.name), ["Ann"])
        XCTAssertEqual(names(store, first), ["them": "Ann"])
        XCTAssertEqual(names(store, second), ["them-2": "Ann"])
        XCTAssertEqual(store.meeting(second)?.voices["them-2"]?.confirmed, false)
        XCTAssertEqual(store.people[0].samples.count, 1, "a name found by its sound teaches nothing")

        let reloaded = self.store()
        reloaded.load()
        XCTAssertEqual(reloaded.people, store.people)
        XCTAssertEqual(reloaded.meetings, store.meetings)
        let permissions = try FileManager.default.attributesOfItem(atPath: folder.appendingPathComponent("people.json").path)[.posixPermissions]
        XCTAssertEqual(permissions as? Int, 0o600)
    }

    func testAnUnsureVoiceIsOnlySuggestedUntilConfirmed() throws {
        let store = store()
        let first = meeting(store, day: 1, ["them": ann])
        let second = meeting(store, day: 2, ["them": near(ann, 0.5)])
        let third = meeting(store, day: 3, ["them": near(ann, 0.3)])
        store.setSpeakerName(first, key: "them", name: "Ann")
        XCTAssertEqual(names(store, second), [:])
        XCTAssertEqual(store.suggestion("them", in: try XCTUnwrap(store.meeting(second)))?.name, "Ann")
        XCTAssertNil(store.suggestion("them", in: try XCTUnwrap(store.meeting(third))))

        store.rejectSuggestion(second, key: "them")
        XCTAssertNil(store.suggestion("them", in: try XCTUnwrap(store.meeting(second))))
        XCTAssertEqual(names(store, second), [:])

        store.setSpeakerName(second, key: "them", name: "ann")
        XCTAssertEqual(names(store, second), ["them": "Ann"], "the same person, spelled as first named")
        XCTAssertEqual(store.people.count, 1)
        XCTAssertEqual(store.people[0].samples.count, 2)
    }

    func testCorrectingANameTeachesTheRightPersonAndFixesOtherMeetings() {
        let store = store()
        let first = meeting(store, day: 1, ["them": ann])
        let second = meeting(store, day: 2, ["them": near(ann, 0.9)])
        store.setSpeakerName(first, key: "them", name: "Dan")
        XCTAssertEqual(names(store, second), ["them": "Dan"])
        store.setSpeakerName(first, key: "them", name: "Eve")
        XCTAssertEqual(store.people.map(\.name), ["Eve"])
        XCTAssertEqual(names(store, first), ["them": "Eve"])
        XCTAssertEqual(names(store, second), ["them": "Eve"])
    }

    func testAWrongAutomaticNameCanBeTakenAwayAndStaysAway() {
        let store = store()
        let first = meeting(store, day: 1, ["them": ann])
        let second = meeting(store, day: 2, ["them": near(ann, 0.9)])
        store.setSpeakerName(first, key: "them", name: "Ann")
        store.setSpeakerName(second, key: "them", name: "")
        XCTAssertEqual(names(store, second), [:])
        store.updatePerson(store.people[0].id, name: "Anna", emails: [])
        XCTAssertEqual(names(store, second), [:])
        XCTAssertEqual(names(store, first), ["them": "Anna"])
    }

    func testRenamingToAnotherPersonJoinsThem() {
        let store = store()
        let first = meeting(store, day: 1, ["them": ann])
        let second = meeting(store, day: 2, ["them": bob])
        store.setSpeakerName(first, key: "them", name: "Fay")
        store.setSpeakerName(second, key: "them", name: "Fay Hill")
        XCTAssertEqual(store.people.count, 2)
        store.updatePerson(store.people.first { $0.name == "Fay" }!.id, name: "Fay Hill", emails: [])
        XCTAssertEqual(store.people.map(\.name), ["Fay Hill"])
        XCTAssertEqual(store.people[0].samples.count, 2)
        XCTAssertEqual(names(store, first), ["them": "Fay Hill"])
        XCTAssertEqual(store.meetingCount(store.people[0].id), 2)
    }

    func testEditingTheDetailsOfAnIdentifiedSpeaker() throws {
        let store = store()
        let first = meeting(store, day: 1, ["them": ann, "them-2": bob])
        let second = meeting(store, day: 2, ["them": near(ann, 0.9)])
        store.setSpeakerName(first, key: "them", name: "Ann", emails: ["a@x.com"])
        store.setSpeakerName(first, key: "them-2", name: "Bob", emails: ["b@x.com"])
        XCTAssertEqual(store.identified("them", in: try XCTUnwrap(store.meeting(second)))?.emails, ["a@x.com"])

        store.updateSpeaker(second, key: "them", name: " Ann Lee ", emails: ["a@x.com", "lee@y.com"])
        XCTAssertEqual(names(store, first), ["them": "Ann Lee", "them-2": "Bob"])
        XCTAssertEqual(names(store, second), ["them": "Ann Lee"])
        XCTAssertEqual(store.people.first { $0.name == "Ann Lee" }?.emails, ["a@x.com", "lee@y.com"])

        // The name of somebody else moves this speaker to them; nobody is joined and no address is lost.
        store.updateSpeaker(second, key: "them", name: "bob", emails: ["a@x.com"])
        XCTAssertEqual(names(store, second), ["them": "Bob"])
        XCTAssertEqual(names(store, first), ["them": "Ann Lee", "them-2": "Bob"])
        XCTAssertEqual(store.people.first { $0.name == "Ann Lee" }?.emails, ["a@x.com", "lee@y.com"])
        XCTAssertEqual(store.people.first { $0.name == "Bob" }?.emails, ["b@x.com"])

        store.updateSpeaker(second, key: "them", name: " ", emails: [])
        XCTAssertEqual(names(store, second), ["them": "Bob"], "an empty name changes nothing")
        store.setSpeakerName(second, key: "them", name: "")
        XCTAssertNil(store.identified("them", in: try XCTUnwrap(store.meeting(second))))
    }

    func testNamingOneLineLeavesTheOthersAlone() throws {
        let store = store()
        let call = Meeting(title: "Call", start: Date(), end: Date(), segments: (0..<5).map {
            MeetingSegment(start: Double($0), end: Double($0) + 1, speaker: $0 == 4 ? .me : .them, text: "line \($0)")
        })
        store.save(call)
        func shown() -> [String] { store.meeting(call.id).map { meeting in meeting.segments.map(meeting.displayName) } ?? [] }
        func segment(_ line: Int) throws -> MeetingSegment { try XCTUnwrap(store.meeting(call.id)?.segments[line]) }
        XCTAssertFalse(MeetingStore.coversOnePerson(try segment(0), in: call))

        store.setLineSpeaker(call.id, segment: try segment(1), name: "Dora", emails: ["d@x.com"])
        XCTAssertEqual(shown(), ["Them", "Dora", "Them", "Them", "Me"])
        XCTAssertEqual(store.people.map(\.emails), [["d@x.com"]])
        store.setLineSpeaker(call.id, segment: try segment(2), name: "Emil")
        store.setLineSpeaker(call.id, segment: try segment(3), name: "d@x.com")
        XCTAssertEqual(shown(), ["Them", "Dora", "Emil", "Dora", "Me"])
        XCTAssertEqual(try segment(1).speakerKey, try segment(3).speakerKey, "one person is one speaker")

        // Clearing gives the lines back to the undivided side.
        store.setSpeakerName(call.id, key: try segment(1).speakerKey, name: "")
        XCTAssertEqual(shown(), ["Them", "Them", "Emil", "Them", "Me"])
        XCTAssertNil(try segment(1).voice)
    }

    func testALineCanBeMovedFromAWrongVoice() throws {
        let store = store()
        let id = meeting(store, day: 1, ["them": ann, "them-2": bob])
        store.setSpeakerName(id, key: "them", name: "Ann")
        store.setSpeakerName(id, key: "them-2", name: "Bob")
        let line = try XCTUnwrap(store.meeting(id)?.segments[1])
        XCTAssertTrue(MeetingStore.coversOnePerson(line, in: try XCTUnwrap(store.meeting(id))))
        store.setLineSpeaker(id, segment: line, name: "ann")
        XCTAssertEqual(store.meeting(id)?.segments.map(\.voice), [1, 1])
        store.setLineSpeaker(id, segment: try XCTUnwrap(store.meeting(id)?.segments[1]), name: "Carl")
        XCTAssertEqual(store.meeting(id)?.segments.map(\.voice), [1, 2], "Bob's number is free, but his name is not Carl's")
    }

    func testDetailsOfASpeakerKnownByNameOnly() throws {
        let store = store()
        var call = Meeting(title: "Call", start: Date(), end: Date(), segments: [MeetingSegment(start: 0, end: 1, speaker: .them, text: "Hi")])
        call.speakerNames = ["them": "ann"]
        store.save(call)
        XCTAssertNil(store.identified("them", in: call))
        store.updateSpeaker(call.id, key: "them", name: "Ann", emails: ["a@x.com"])
        XCTAssertEqual(names(store, call.id), ["them": "Ann"])
        XCTAssertEqual(store.identified("them", in: try XCTUnwrap(store.meeting(call.id)))?.emails, ["a@x.com"])
    }

    func testForgettingRemovesAutomaticNamesAndKeepsGivenOnes() {
        let store = store()
        let first = meeting(store, day: 1, ["them": ann])
        let second = meeting(store, day: 2, ["them": near(ann, 0.9)])
        store.setSpeakerName(first, key: "them", name: "Ann")
        store.forgetPerson(store.people[0].id)
        XCTAssertEqual(store.people, [])
        XCTAssertEqual(names(store, first), ["them": "Ann"])
        XCTAssertEqual(names(store, second), [:])
    }

    // MARK: Addresses

    private func invited(_ store: MeetingStore, _ id: UUID, _ people: [(String, String)]) {
        var meeting = store.meeting(id)!
        meeting.event = CalendarEvent(id: "e", title: "Sync", start: meeting.start, end: meeting.start + 60,
                                      attendees: people.map(\.0), attendeeEmails: people.map(\.1))
        store.save(meeting)
    }

    func testAPersonHoldsSeveralAddressesAndIsInvitedOnce() throws {
        let store = store()
        let first = meeting(store, day: 1, ["them": ann])
        let second = meeting(store, day: 2, ["them": bob])
        invited(store, first, [("al@home.com", "al@home.com"), ("Bob", "bob@x.com"), ("ann.lee@work.com", "Ann.Lee@work.com")])
        store.setSpeakerName(first, key: "them", name: "Ann Lee", emails: ["AL@home.com"])
        XCTAssertEqual(store.people.map(\.emails), [["al@home.com"]])
        store.updatePerson(store.people[0].id, name: "Ann Lee", emails: ["al@home.com", "ann.lee@work.com"])
        XCTAssertEqual(store.invitees(store.meeting(first)?.event),
                       [.init(name: "Ann Lee", emails: ["al@home.com", "ann.lee@work.com"]), .init(name: "Bob", emails: ["bob@x.com"])])

        // The calendar knows her by another name there, but the address is hers.
        invited(store, second, [("A. Lee", "ann.lee@work.com")])
        XCTAssertEqual(store.invitees(store.meeting(second)?.event).map(\.name), ["Ann Lee"])

        let reloaded = self.store()
        reloaded.load()
        XCTAssertEqual(reloaded.people, store.people)
        XCTAssertEqual(reloaded.meetings, store.meetings)
    }

    func testNamingSomebodyInvitedKeepsTheirAddressEvenWithoutAVoice() {
        let store = store()
        let call = Meeting(title: "Call", start: Date(), end: Date(), segments: [MeetingSegment(start: 0, end: 1, speaker: .them, text: "Hi")])
        store.save(call)
        invited(store, call.id, [("Bob", "bob@x.com")])
        store.setSpeakerName(call.id, key: "them", name: "bob")
        XCTAssertEqual(store.people.map(\.name), ["bob"])
        XCTAssertEqual(store.people.map(\.emails), [["bob@x.com"]])
        XCTAssertEqual(store.meetingCount(store.people[0].id), 1)
        store.updatePerson(store.people[0].id, name: "Bob Ray", emails: ["bob@x.com"])
        XCTAssertEqual(names(store, call.id), ["them": "Bob Ray"])
    }

    func testAnAddressIsNeverLeftAsAName() {
        let store = store()
        var call = Meeting(title: "Call", start: Date(), end: Date(), segments: [MeetingSegment(start: 0, end: 1, speaker: .them, text: "Hi")])
        call.speakerNames = ["them": "ann.lee@work.com"]
        store.save(call)
        let other = meeting(store, day: 1, ["them": ann])
        store.setSpeakerName(other, key: "them", name: "ann.lee@work.com")
        XCTAssertEqual(store.people.map(\.name), ["Ann Lee"])
        XCTAssertEqual(names(store, other), ["them": "Ann Lee"])
        XCTAssertEqual(names(store, call.id), ["them": "Ann Lee"], "the address is known to be hers now")
    }

    func testAnAddressBelongsToOnePersonAndJoinedPeopleShareTheirs() {
        let store = store()
        let first = meeting(store, day: 1, ["them": ann])
        let second = meeting(store, day: 2, ["them": bob])
        store.setSpeakerName(first, key: "them", name: "Ann", emails: ["a@x.com", "shared@x.com"])
        store.setSpeakerName(second, key: "them", name: "Bob", emails: ["b@x.com", "shared@x.com"])
        XCTAssertEqual(store.people.map(\.emails), [["a@x.com"], ["b@x.com", "shared@x.com"]])
        store.updatePerson(store.people[1].id, name: "Ann", emails: store.people[1].emails)
        XCTAssertEqual(store.people.map(\.name), ["Ann"])
        XCTAssertEqual(store.people.map(\.emails), [["b@x.com", "shared@x.com", "a@x.com"]])
    }

    func testAddressesAreReadFromTextAndNamesGuessed() {
        XCTAssertEqual(EmailAddress.list("Ann@X.com, bob@x.com; nobody ann@x.com"), ["ann@x.com", "bob@x.com"])
        XCTAssertNil(EmailAddress.normalized("Ann Lee"))
        XCTAssertEqual(EmailAddress.suggestedName("ann.lee+work@x.com"), "Ann Lee")
        XCTAssertEqual(EmailAddress.suggestedName("max@x.com"), "Max")
    }

    func testPeopleSavedWithoutAddressesAreRead() throws {
        let json = #"[{"id":"\#(UUID().uuidString)","name":"Ann","updated":0,"samples":[]}]"#
        XCTAssertEqual(try JSONDecoder().decode([Person].self, from: Data(json.utf8)).map(\.emails), [[]])
    }

    func testMatchingNeedsALeadAndNamesAPersonOnce() {
        let a = Person(name: "A", samples: [.init(meeting: UUID(), speakerKey: "them", recorded: Date(), print: print([1, 0, 0]))])
        let b = Person(name: "B", samples: [.init(meeting: UUID(), speakerKey: "them", recorded: Date(), print: print([0, 1, 0]))])
        func match(_ voices: [String: [Float]], _ people: [Person], taken: Set<UUID> = []) -> [String: VoiceMatcher.Match] {
            VoiceMatcher.match(voices.mapValues { MeetingVoice(print: print($0)) }, people: people, taken: taken)
        }
        XCTAssertEqual(match(["them": [0.72, 0.69, 0]], [a, b]), ["them": .maybe(a.id)], "too close to call")
        XCTAssertEqual(match(["them": [0.8, 0, 0.6], "them-2": [1, 0, 0]], [a, b]), ["them": .maybe(a.id), "them-2": .sure(a.id)])
        XCTAssertEqual(match(["them": [1, 0, 0]], [a, b], taken: [a.id]), ["them": .maybe(a.id)])
        var other = MeetingVoice(print: VoicePrint(model: "another", seconds: 9, values: [1, 0, 0]))
        XCTAssertEqual(VoiceMatcher.match(["them": other], people: [a]), [:], "models do not mix")
        other.print = print([1, 0, 0])
        other.rejected = [a.id]
        XCTAssertEqual(VoiceMatcher.match(["them": other], people: [a]), [:])
    }

    // MARK: Transcribing again

    private func recorded(_ store: MeetingStore) throws -> UUID {
        let track = MeetingAudioTrack(speaker: .them, fileName: "\(UUID().uuidString)-them.wav", offset: 3)
        let writer = try WaveFileWriter(url: store.audioURL(track))
        try writer.append(meetingTone(8, amplitude: 0.3))
        try writer.close()
        let meeting = Meeting(title: "Call", start: Date(), end: Date(), audio: [track])
        store.save(meeting)
        return meeting.id
    }

    func testIdentifyingSpeakersRecognizesPeopleAndNamesFollowTheirVoice() async throws {
        let store = store()
        store.setSpeakerName(meeting(store, day: 1, ["them": bob]), key: "them", name: "Bob")
        let id = try recorded(store)
        store.voicePrinter = FakePrinter(values: [ann, near(bob, 0.9)])
        try await store.identifySpeakersAgain(id, speechModel: "scribe_v3", diarizer: TwoVoices())
        XCTAssertEqual(names(store, id), ["them-2": "Bob"])
        XCTAssertEqual(try XCTUnwrap(store.meeting(id)?.voices["them"]?.print.seconds), 3.7, accuracy: 0.01)

        store.setSpeakerName(id, key: "them", name: "Ann")
        // The provider numbers the voices the other way around this time.
        store.voicePrinter = FakePrinter(values: [near(bob, 0.9), near(ann, 0.95)])
        try await store.identifySpeakersAgain(id, speechModel: "scribe_v3", diarizer: TwoVoices())
        XCTAssertEqual(names(store, id), ["them": "Bob", "them-2": "Ann"])
        XCTAssertEqual(store.people.first { $0.name == "Ann" }?.samples.map(\.speakerKey), ["them-2"])
        XCTAssertEqual(store.meeting(id)?.voices["them-2"]?.confirmed, true)
    }

    func testANameGivenToTheWholeOtherSideStaysOnlyWithASingleVoice() async throws {
        let store = store()
        let group = try recorded(store), call = try recorded(store)
        store.setSpeakerName(group, key: "them", name: "Ann")
        store.setSpeakerName(call, key: "them", name: "Ann")
        store.voicePrinter = FakePrinter(values: [bob, carl])
        try await store.identifySpeakersAgain(group, speechModel: "scribe_v3", diarizer: TwoVoices())
        XCTAssertEqual(names(store, group), [:])
        XCTAssertEqual(store.people, [])
        store.voicePrinter = FakePrinter(values: [ann])
        try await store.identifySpeakersAgain(call, speechModel: "scribe_v3", diarizer: OneVoice())
        XCTAssertEqual(names(store, call), ["them": "Ann"])
        XCTAssertEqual(store.people.map(\.name), ["Ann"])
    }

    func testATranscriptSurvivesWhenVoicesCannotBeCompared() async throws {
        let store = store()
        let id = try recorded(store)
        store.voicePrinter = BrokenPrinter()
        try await store.identifySpeakersAgain(id, speechModel: "scribe_v3", diarizer: TwoVoices())
        XCTAssertEqual(store.meeting(id)?.segments.count, 2)
        XCTAssertEqual(store.meeting(id)?.warning, "The voices of this meeting could not be compared with the people you know. No room.")
    }

    // MARK: Speech

    func testWindowsUseTheLongestSpeechAndRepeatShortSpeech() throws {
        let pcm = meetingTone(60, amplitude: 0.3)
        XCTAssertNil(VoiceSpeech.windows(pcm, spans: [0...1, 5...6.2, 8...9]), "too little speech")
        let short = try XCTUnwrap(VoiceSpeech.windows(pcm, spans: [10...12.8]))
        XCTAssertEqual(short.windows.map(\.count), [80_000])
        XCTAssertEqual(short.seconds, 2.5, accuracy: 0.01)
        XCTAssertEqual(short.windows[0][0], short.windows[0][40_000])
        let long = try XCTUnwrap(VoiceSpeech.windows(pcm, spans: [0...10.3, 10.3...60]))
        XCTAssertEqual(long.windows.count, 6)
        XCTAssertEqual(long.seconds, 30, accuracy: 0.01)
        XCTAssertNil(VoiceSpeech.windows(pcm, spans: [70...80]), "past the end of the recording")
    }

    func testSilenceIsNeverPartOfAVoice() throws {
        // 40 quiet seconds, 4 s of sound, 6 quiet seconds, and 3 s of sound.
        let pcm = meetingTone(40, amplitude: 0.0002) + meetingTone(4, amplitude: 0.3) + meetingTone(6, amplitude: 0.0002) + meetingTone(3, amplitude: 0.3)
        XCTAssertNil(VoiceSpeech.windows(pcm, spans: [0...39]))
        let speech = try XCTUnwrap(VoiceSpeech.windows(pcm, spans: [0...39, 39...53]))
        XCTAssertEqual(speech.seconds, 7, accuracy: 0.5)
        XCTAssertEqual(speech.windows.count, 1)
    }

    func testOldVoiceprintsAreMadeAgainFromTheRecording() async throws {
        let store = store()
        store.voicePrinter = FixedPrinter(values: ann)
        let silent = meetingTone(10, amplitude: 0.0002), track = MeetingAudioTrack(speaker: .them, fileName: "t.wav", offset: 0)
        try FileManager.default.createDirectory(at: store.audioFolder, withIntermediateDirectories: true)
        try Wave.file(silent + meetingTone(10, amplitude: 0.3)).write(to: store.audioURL(track))
        var call = Meeting(title: "Call", start: Date(), end: Date(), segments: [
            MeetingSegment(start: 0, end: 9, speaker: .them, text: "a", voice: 1), MeetingSegment(start: 11, end: 19, speaker: .them, text: "b", voice: 2)])
        call.audio = [track]
        call.voices = ["them": MeetingVoice(print: print(bob)), "them-2": MeetingVoice(print: print(carl))]
        store.save(call)
        let gone = meeting(store, day: 1, ["them": bob])
        store.setSpeakerName(call.id, key: "them-2", name: "Ann")
        store.setSpeakerName(gone, key: "them", name: "Bob")
        XCTAssertEqual(names(store, call.id), ["them": "Bob", "them-2": "Ann"], "silence passed for Bob")

        await store.refreshVoices()
        let fresh = try XCTUnwrap(store.meeting(call.id))
        XCTAssertEqual(fresh.speakerNames, ["them-2": "Ann"])
        XCTAssertEqual(fresh.voices.mapValues(\.print.model), ["them-2": "fixed"])
        XCTAssertEqual(store.people.first { $0.name == "Ann" }?.samples.map(\.print.model), ["fixed"])
        XCTAssertEqual(store.meeting(gone)?.voices["them"]?.print.model, "fake", "without a recording it stays")
        XCTAssertEqual(names(store, gone), ["them": "Bob"])
    }

    // MARK: The model

    /// The model the build uses, downloaded the first time.
    private static func package() throws -> URL {
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../../tools/fetch-voice-model.sh").standardized
        let process = Process(), output = Pipe()
        process.executableURL = script
        process.standardOutput = output
        try process.run()
        let path = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "The voice model could not be downloaded.")
        return URL(fileURLWithPath: path.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The model as the app ships it, compiled for the test.
    private func shippedModel() async throws -> CoreMLVoicePrinter {
        let compiled = try await MLModel.compileModel(at: Self.package())
        addTeardownBlock { try? FileManager.default.removeItem(at: compiled) }
        return CoreMLVoicePrinter(url: compiled)
    }

    func testTheModelGivesTheSameVoiceprintAsTheOriginal() async throws {
        // A fixed buzz whose voiceprint was computed with the model's original weights in ONNX Runtime.
        let buzz = (0..<VoiceSpeech.windowSamples).map { index -> Float in
            let time = Float(index) / 16_000
            return 0.1 * ((time * 120).truncatingRemainder(dividingBy: 1) * 2 - 1) * (0.6 + 0.4 * sin(2 * .pi * 3 * time))
        }
        let result = try await shippedModel().voiceprints([[buzz]])[0]
        XCTAssertEqual(result.count, 192)
        XCTAssertGreaterThan(try XCTUnwrap(VoicePrint.similarity(result, VoicePrint.normalized(Self.original))), 0.995)
    }

    /// Checks recognition on named recordings: MOLANZI_VOICES names a folder with `cases.json`, a list of
    /// {"audio", "person", "session", "spans": [[start, end]]}.
    func testRecognizesPeopleInRealMeetings() async throws {
        guard let path = ProcessInfo.processInfo.environment["MOLANZI_VOICES"] else { throw XCTSkip("Set MOLANZI_VOICES to run it.") }
        struct Case: Decodable { var audio: String, person: String, session: String, spans: [[Double]] }
        let cases = try JSONDecoder().decode([Case].self, from: Data(contentsOf: URL(fileURLWithPath: path).appendingPathComponent("cases.json")))
        var pcm: [String: Data] = [:]
        for audio in Set(cases.map(\.audio)) { pcm[audio] = try MeetingAudioFile.pcm(URL(fileURLWithPath: audio)) }
        let speech = cases.map { VoiceSpeech.windows(pcm[$0.audio]!, spans: $0.spans.map { $0[0]...$0[1] }) }
        let printer = try await shippedModel()
        let values = try await printer.voiceprints(speech.compactMap { $0?.windows })
        var next = values.makeIterator()
        let prints = speech.map { $0.map { VoicePrint(model: printer.model, seconds: $0.seconds, values: next.next()!) } }
        var counts: [String: Int] = [:]
        for (index, test) in cases.enumerated() {
            guard let print = prints[index] else { counts["too short", default: 0] += 1; continue }
            let people = Dictionary(grouping: cases.indices.filter { cases[$0].session != test.session && prints[$0] != nil }, by: { cases[$0].person })
                .map { name, own in Person(name: name, samples: own.map { .init(meeting: UUID(), speakerKey: "them", recorded: Date(), print: prints[$0]!) }) }
            let known = people.contains { $0.name == test.person }
            let match = VoiceMatcher.match(["them": MeetingVoice(print: print)], people: people)["them"]
            func name(_ id: UUID) -> String { people.first { $0.id == id }!.name }
            let outcome: String
            switch match {
            case .sure(let id): outcome = name(id) == test.person ? "named right" : "NAMED WRONG"
            case .maybe(let id): outcome = name(id) == test.person ? "suggested right" : "suggested wrong"
            case nil: outcome = known ? "missed" : "left open"
            }
            counts[(known ? "known: " : "new: ") + outcome, default: 0] += 1
            Swift.print(test.session, test.person, String(format: "%.0f s", print.seconds), outcome)
        }
        Swift.print("RESULT", counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))
        XCTAssertNil(counts["known: NAMED WRONG"])
        XCTAssertNil(counts["new: NAMED WRONG"])
    }

    private static let original: [Float] = [
        0.051, 0.005, 0.068, -0.067, 0.042, -0.062, 0.010, 0.030, -0.001, -0.160, 0.098, -0.123, -0.023, -0.083, -0.028, 0.009,
        0.022, 0.042, -0.033, 0.177, 0.082, 0.054, 0.089, -0.019, 0.047, 0.092, -0.080, 0.001, -0.056, -0.173, -0.019, -0.085,
        -0.045, 0.108, 0.027, 0.097, -0.051, -0.003, 0.008, -0.042, 0.005, -0.005, 0.066, 0.074, -0.042, 0.039, -0.068, 0.044,
        0.035, 0.032, 0.004, -0.061, 0.004, -0.070, 0.015, 0.047, -0.041, -0.067, 0.082, 0.074, 0.064, 0.047, 0.046, -0.023,
        0.002, -0.007, 0.157, -0.067, -0.048, -0.107, -0.079, 0.060, -0.022, -0.002, -0.006, 0.076, 0.030, 0.059, 0.054, 0.034,
        0.034, -0.023, 0.092, 0.034, 0.046, -0.222, -0.008, -0.021, 0.033, -0.120, 0.046, 0.060, 0.050, 0.018, 0.012, -0.210,
        0.059, -0.097, -0.028, 0.043, 0.029, -0.013, -0.129, -0.106, -0.046, 0.020, -0.033, -0.060, 0.160, 0.075, 0.029, -0.103,
        -0.046, -0.064, 0.008, 0.169, 0.098, -0.143, 0.077, -0.042, 0.066, -0.009, -0.035, 0.091, -0.005, 0.025, -0.031, -0.121,
        -0.036, 0.076, 0.020, -0.046, 0.052, -0.050, -0.009, 0.010, -0.071, -0.008, 0.026, 0.095, 0.002, 0.084, -0.051, 0.032,
        -0.082, -0.027, -0.008, -0.042, -0.006, 0.184, -0.164, 0.031, -0.095, 0.015, -0.014, 0.023, -0.031, 0.023, 0.039, -0.046,
        0.049, -0.028, -0.101, -0.225, -0.042, 0.019, 0.085, 0.037, 0.005, 0.045, -0.046, -0.047, 0.051, -0.115, -0.145, 0.070,
        -0.059, 0.059, -0.037, 0.021, 0.092, -0.074, 0.047, -0.027, -0.094, -0.013, -0.128, 0.088, -0.041, 0.130, 0.015, 0.019
    ]
}
