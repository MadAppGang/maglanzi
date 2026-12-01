import AppKit
import Combine
import MolanziCore
import MolanziVoice

/// Offers to transcribe calls, records them, and keeps the finished meetings.
@MainActor
final class MeetingCenter: ObservableObject {
    static let offersKey = "meetingOffersDisabled"
    static let presetKey = "meetingPreset"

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
    @Published private(set) var error: String?
    @Published private(set) var retranscribing: Set<UUID> = []
    private let defaults: UserDefaults
    private var subscriptions: Set<AnyCancellable> = []

    init(store: MeetingStore, defaults: UserDefaults = .standard, calendarSource: CalendarSource? = nil) {
        self.defaults = defaults
        let calendarSource = calendarSource ?? MacCalendarSource()
        self.store = store
        detector = MeetingDetector(defaults: defaults)
        recorder = MeetingRecorder(store: store, detector: detector)
        calendars = MeetingCalendars(source: calendarSource, defaults: defaults)
        offers = !defaults.bool(forKey: Self.offersKey)
        let saved = defaults.data(forKey: Self.presetKey).flatMap { try? JSONDecoder().decode(DictationPreset.self, from: $0) }
        preset = saved ?? Self.defaultPreset
        // Changes of the parts reach the views that show the center.
        for publisher in [detector.objectWillChange.eraseToAnyPublisher(), recorder.objectWillChange.eraseToAnyPublisher(),
                          store.objectWillChange.eraseToAnyPublisher(), calendars.objectWillChange.eraseToAnyPublisher()] {
            publisher.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &subscriptions)
        }
    }

    /// The recommended local speech model, so that meetings stay on this Mac unless the user chooses otherwise.
    static var defaultPreset: DictationPreset {
        DictationPreset(speechProvider: .local, speechModel: VoiceModelCatalog.suggestedSpeechModel(.local), textProvider: nil)
    }

    func start(monitor: DictationMonitor) {
        store.load()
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

    /// Starts recording, with the calendar event happening now when there is one.
    func record(app: MeetingApp? = nil) {
        guard !recorder.isRecording else { return }
        error = nil
        Task {
            let event = calendars.access == .granted ? await calendars.event() : nil
            do { try await recorder.start(preset: transcriptionPreset, app: app, event: event) } catch {
                self.error = error.localizedDescription
            }
        }
    }

    func finish() { Task { await recorder.stop() } }

    func transcribeAgain(_ id: UUID, preset: DictationPreset) {
        guard !retranscribing.contains(id) else { return }
        retranscribing.insert(id)
        Task {
            do { try await store.transcribeAgain(id, preset: preset) } catch { self.error = error.localizedDescription }
            retranscribing.remove(id)
        }
    }

    private var transcriptionPreset: DictationPreset {
        var preset = preset
        preset.textProvider = nil
        return preset
    }

    /// The transcript as plain text, one line per turn.
    static func text(_ meeting: Meeting) -> String {
        var lines = [meeting.title]
        for segment in meeting.segments {
            lines.append(speaker(segment.speaker) + ": " + segment.text)
        }
        if let note = meeting.note { lines.append("\nNote: " + note) }
        return lines.joined(separator: "\n")
    }

    static func speaker(_ speaker: MeetingSpeaker) -> String { speaker == .me ? "Me" : "Them" }
}
