import AppKit
import Combine
import MolanziCore
import MolanziVoice

/// Offers to transcribe calls, records them, and keeps the finished meetings.
@MainActor
final class MeetingCenter: ObservableObject {
    static let offersKey = "meetingOffersDisabled"
    static let presetKey = "meetingPreset"
    static let summaryPresetKey = "meetingSummaryPreset"
    static let speakersNotIdentifiedKey = "meetingSpeakersNotIdentified"

    let detector: MeetingDetector
    let recorder: MeetingRecorder
    let store: MeetingStore
    let calendars: MeetingCalendars
    /// Notices calls in other apps and offers to transcribe them.
    @Published var offers: Bool {
        didSet {
            defaults.set(!offers, forKey: Self.offersKey)
            offers ? detector.start() : detector.stop()
        }
    }
    /// How meetings are transcribed; cleanup is never applied to meetings.
    @Published var preset: DictationPreset {
        didSet { if let data = try? JSONEncoder().encode(preset) { defaults.set(data, forKey: Self.presetKey) } }
    }
    /// The text model that summarizes meetings; when set, every finished meeting is summarized.
    @Published var summaryPreset: DictationPreset? {
        didSet {
            if let summaryPreset, let data = try? JSONEncoder().encode(summaryPreset) {
                defaults.set(data, forKey: Self.summaryPresetKey)
            } else { defaults.removeObject(forKey: Self.summaryPresetKey) }
        }
    }
    /// Tells the voices of every finished meeting apart when its speech model can.
    @Published var identifiesSpeakers: Bool { didSet { defaults.set(!identifiesSpeakers, forKey: Self.speakersNotIdentifiedKey) } }
    @Published private(set) var error: String?
    /// What went wrong with a meeting's last transcription or summary, in plain words.
    @Published private(set) var failures: [UUID: String] = [:]
    private let defaults: UserDefaults
    private var subscriptions: Set<AnyCancellable> = []

    init(store: MeetingStore, defaults: UserDefaults = .standard, calendarSource: CalendarSource? = nil,
         googleCalendars: GoogleCalendarSource? = nil) {
        self.defaults = defaults
        // Tests that bring their own calendars get no Google sign-in.
        let google = googleCalendars ?? (calendarSource == nil ? GoogleSignIn.calendarSource(defaults: defaults) : nil)
        let calendarSource = calendarSource ?? MacCalendarSource()
        self.store = store
        detector = MeetingDetector(defaults: defaults)
        recorder = MeetingRecorder(store: store, detector: detector)
        calendars = MeetingCalendars(source: calendarSource,
                                     google: google,
                                     defaults: defaults)
        offers = !defaults.bool(forKey: Self.offersKey)
        let saved = defaults.data(forKey: Self.presetKey).flatMap { try? JSONDecoder().decode(DictationPreset.self, from: $0) }
        preset = saved ?? Self.defaultPreset
        summaryPreset = defaults.data(forKey: Self.summaryPresetKey).flatMap { try? JSONDecoder().decode(DictationPreset.self, from: $0) }
        identifiesSpeakers = !defaults.bool(forKey: Self.speakersNotIdentifiedKey)
        // Changes of the parts reach the views that show the center.
        for publisher in [detector.objectWillChange.eraseToAnyPublisher(), recorder.objectWillChange.eraseToAnyPublisher(),
                          store.objectWillChange.eraseToAnyPublisher(), calendars.objectWillChange.eraseToAnyPublisher()] {
            publisher.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subscriptions)
        }
        recorder.onFinish = { [weak self] meeting, _ in self?.finished(meeting) }
        recorder.onNextCall = { [weak self] left, failure in
            guard let self else { return }
            if let failure {
                self.error = "The next call is not recorded: " + failure.localizedDescription
            } else { Task { await self.attachEvent(after: left.event) } }
        }
    }

    /// The recommended local speech model, so that meetings stay on this Mac unless the user chooses otherwise.
    static var defaultPreset: DictationPreset {
        DictationPreset(speechProvider: .local, speechModel: VoiceModelCatalog.suggestedSpeechModel(.local), textProvider: nil)
    }

    func start(monitor: DictationMonitor) {
        store.load()
        Task { await store.refreshVoices() }
        if offers { detector.start() }
        // Our own dictation uses the microphone too; it is never a call.
        monitor.$progress.map { $0?.active == true }.removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] active in self?.detector.setOwnRecording(active) }.store(in: &subscriptions)
        if calendars.access == .granted { Task { await calendars.refresh() } }
    }

    func stop() {
        detector.stop()
        Task { await recorder.stop() }
    }

    /// Between asking to record and the recording running.
    @Published private(set) var isStarting = false

    /// Starts recording at once, then adds the calendar event happening now when there is one.
    func record(app: MeetingApp? = nil) {
        guard !recorder.isRecording, !isStarting else { return }
        error = nil
        isStarting = true
        Task {
            // The app is what tells one call from the next, also when the user starts the recording from the window.
            do { try await recorder.start(preset: transcriptionPreset, app: app ?? detector.callApp()) } catch {
                self.error = error.localizedDescription
                isStarting = false
                return
            }
            isStarting = false
            await attachEvent()
        }
    }

    /// Looking up the event can wait on the network, so it never holds up the recording.
    private func attachEvent(after last: CalendarEvent? = nil) async {
        guard calendars.enabled, let id = recorder.meeting?.id, let event = await calendars.event(after: last),
              recorder.meeting?.id == id else { return }
        recorder.attach(event)
    }

    func finish() { Task { await recorder.stop() } }

    /// Ends the meeting and records the rest as a new one.
    func nextCall() { Task { await recorder.nextCall() } }

    /// Tells the people on the other side apart whenever the preset's provider can.
    func transcribeAgain(_ id: UUID, preset: DictationPreset) {
        guard store.work[id] == nil else { return }
        failures[id] = nil
        var preset = preset
        preset.textProvider = nil
        Task { await run(id) { try await self.store.transcribeAgain(id, preset: preset, identifySpeakers: MeetingStore.canIdentifySpeakers(preset)) } }
    }

    /// Summarizes with the given text model, or with the one chosen in settings.
    func summarize(_ id: UUID, preset: DictationPreset? = nil) {
        guard store.work[id] == nil, let preset = preset ?? summaryPreset else { return }
        failures[id] = nil
        Task { await run(id) { try await self.store.summarize(id, preset: preset) } }
    }

    func cancelWork(_ id: UUID) { store.cancelWork(id) }

    func dismissFailure(_ id: UUID) { failures[id] = nil }

    private func run(_ id: UUID, _ work: () async throws -> Void) async {
        do { try await work() } catch is CancellationError {} catch let error as URLError where error.code == .cancelled {} catch {
            failures[id] = error.localizedDescription
        }
    }

    private func finished(_ meeting: Meeting) {
        guard !meeting.segments.isEmpty else { return }
        let preset = transcriptionPreset
        Task {
            if Self.identifies(meeting, preset: preset, enabled: identifiesSpeakers) {
                await run(meeting.id) { try await self.store.transcribeAgain(meeting.id, preset: preset, identifySpeakers: true) }
            }
            // After the voices, so that the summary knows the names.
            summarize(meeting.id)
        }
    }

    /// Only a meeting whose other side spoke has voices to tell apart.
    static func identifies(_ meeting: Meeting, preset: DictationPreset, enabled: Bool) -> Bool {
        enabled && MeetingStore.canIdentifySpeakers(preset) && meeting.segments.contains { $0.speaker == .them }
            && meeting.audio.contains { $0.speaker == .them }
    }

    private var transcriptionPreset: DictationPreset {
        var preset = preset
        preset.textProvider = nil
        return preset
    }

    // MARK: Text

    /// The summary, then the transcript one line per turn, then the note.
    func text(_ meeting: Meeting) -> String {
        var lines = [meeting.title, Self.when(meeting)]
        if let summary = meeting.summary {
            lines += ["", "Summary", summary.overview]
            for (title, items) in [("Topics", summary.topics), ("Results", summary.outcomes), ("Action items", summary.actionItems)]
            where !items.isEmpty {
                lines += ["", title + ":"] + items.map { "- " + $0 }
            }
            lines += ["", "Transcript"]
        } else { lines.append("") }
        for segment in meeting.segments {
            lines.append("[" + Self.clock(segment.start) + "] " + store.displayName(segment, in: meeting) + ": " + segment.text)
        }
        if let note = meeting.note { lines += ["", "Note: " + note] }
        return lines.joined(separator: "\n")
    }

    nonisolated static func speaker(_ speaker: MeetingSpeaker) -> String { speaker == .me ? "Me" : "Them" }

    nonisolated static func when(_ meeting: Meeting) -> String {
        let start = meeting.start.formatted(date: .abbreviated, time: .shortened)
        guard let end = meeting.end else { return start }
        let minutes = max(1, Int(end.timeIntervalSince(meeting.start) / 60))
        return start + " · \(minutes) min"
    }

    /// "4:05" or "1:02:09".
    nonisolated static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded(.down)))
        let hours = total / 3600, minutes = total / 60 % 60, rest = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, rest) : String(format: "%d:%02d", minutes, rest)
    }

    /// What a running job on a meeting is doing, for its progress line.
    nonisolated static func label(_ work: MeetingWork) -> String {
        switch work.kind {
        case .transcribing: return work.total > 0 ? "Transcribing · \(work.done) of \(work.total)" : "Transcribing…"
        case .identifyingSpeakers: return "Identifying speakers…"
        case .summarizing: return "Summarizing…"
        case .compressing: return "Compressing audio…"
        }
    }

    /// The fraction done, or nil when the job cannot tell.
    nonisolated static func fraction(_ work: MeetingWork) -> Double? {
        guard work.total > 0 else { return nil }
        return min(1, max(0, Double(work.done) / Double(work.total)))
    }

    // MARK: Choices

    /// Dictation actions that have a text model, which can write a summary.
    nonisolated static func summaryChoices(_ library: [NamedHostAction]) -> [(name: String, preset: DictationPreset)] {
        var choices: [(name: String, preset: DictationPreset)] = []
        for entry in library {
            guard case .dictation(let preset) = entry.action, preset.textProvider != nil,
                  !preset.textModel.trimmingCharacters(in: .whitespaces).isEmpty,
                  !choices.contains(where: { $0.preset.textProvider == preset.textProvider && $0.preset.textModel == preset.textModel })
            else { continue }
            choices.append((entry.name + " · " + preset.textModel, preset))
        }
        return choices
    }

    /// The chosen calendars after one is switched; nil means every calendar, including ones added later.
    nonisolated static func choosing(_ id: String, on: Bool, chosen: Set<String>?, all: Set<String>) -> Set<String>? {
        var result = chosen ?? all
        if on { result.insert(id) } else { result.remove(id) }
        return all.isSubset(of: result) ? nil : result
    }

    /// The apps offered in settings: every app listened to, and the suggested ones that are installed.
    nonisolated static func appRows(listened: [MeetingApp], suggested: [MeetingApp], installed: (MeetingApp) -> Bool) -> [MeetingApp] {
        var rows = listened
        for app in suggested where !rows.contains(where: { $0.id == app.id }) && installed(app) { rows.append(app) }
        return rows.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// People to offer beside the invited ones, without saying a name twice.
    nonisolated static func otherPeople(_ people: [Person], invited: [MeetingStore.Invitee]) -> [MeetingStore.Invitee] {
        people.filter { person in !invited.contains { $0.name.localizedCaseInsensitiveCompare(person.name) == .orderedSame } }
            .map { MeetingStore.Invitee(name: $0.name, emails: $0.emails) }
    }

    /// The people whose name or address contains every word typed.
    nonisolated static func matching(_ query: String, _ people: [MeetingStore.Invitee]) -> [MeetingStore.Invitee] {
        let words = query.split(whereSeparator: \.isWhitespace)
        return people.filter { person in
            words.allSatisfy { word in ([person.name] + person.emails).contains { $0.localizedStandardContains(word) } }
        }
    }

    /// The segment and then the speaker's other segments, longest first, for telling a voice by ear.
    nonisolated static func fragments(_ segment: MeetingSegment, in meeting: Meeting) -> [MeetingSegment] {
        [segment] + meeting.segments.filter { $0.speakerKey == segment.speakerKey && $0 != segment }
            .sorted { $0.end - $0.start > $1.end - $1.start }
    }

    /// nil for Me, who always has the accent; others get the tones in turn: "them" 0, "them-2" 1, and so on.
    nonisolated static func toneIndex(_ speakerKey: String) -> Int? {
        if speakerKey == "me" { return nil }
        if speakerKey == "them" { return 0 }
        if speakerKey.hasPrefix("them-"), let number = Int(speakerKey.dropFirst(5)), number > 1 { return number - 1 }
        return speakerKey.unicodeScalars.reduce(0) { $0 + Int($1.value) } % 4
    }

    /// The meeting's length on its audio timeline.
    nonisolated static func audioLength(_ meeting: Meeting) -> TimeInterval {
        let tracks = meeting.audio.map { $0.offset + $0.duration }.max() ?? 0
        if tracks > 0 { return tracks }
        return meeting.end.map { $0.timeIntervalSince(meeting.start) } ?? 0
    }

    /// One track's loudness in `bins` equal steps of the meeting, 0...1; silent where the track has no audio.
    nonisolated static func lane(_ track: MeetingAudioTrack, bins: Int, total: TimeInterval) -> [Float] {
        guard bins > 0, total > 0, track.duration > 0, !track.peaks.isEmpty else { return Array(repeating: 0, count: max(0, bins)) }
        let step = total / Double(bins)
        let count = track.peaks.count
        return (0..<bins).map { bin in
            let from = (Double(bin) * step - track.offset) / track.duration
            let to = (Double(bin + 1) * step - track.offset) / track.duration
            guard to > 0, from < 1 else { return 0 }
            let first = max(0, min(count - 1, Int(from * Double(count))))
            let last = max(first, min(count - 1, Int((to * Double(count)).rounded(.up)) - 1))
            return Float(track.peaks[first...last].max() ?? 0) / 255
        }
    }
}
