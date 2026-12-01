import EventKit
import Foundation

/// Every calendar macOS knows, of every account added in System Settings > Internet Accounts.
@MainActor
public final class MacCalendarSource: CalendarSource {
    public var onChange: (() -> Void)?
    private let store = EKEventStore()
    private var observer: NSObjectProtocol?

    public init() {
        observer = NotificationCenter.default.addObserver(forName: .EKEventStoreChanged, object: store, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.onChange?() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    public var access: CalendarAccess {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: return .granted
        case .notDetermined: return .notDetermined
        default: return .denied
        }
    }

    public func requestAccess() async throws -> Bool {
        let granted = try await store.requestFullAccessToEvents()
        if granted { store.refreshSourcesIfNecessary() }
        return granted
    }

    public func accounts() async throws -> [CalendarAccount] {
        guard access == .granted else { throw MeetingError.calendarDenied }
        let grouped = Dictionary(grouping: store.calendars(for: .event)) { $0.source?.sourceIdentifier ?? "" }
        return grouped.map { id, calendars in
            CalendarAccount(id: id, name: calendars.first?.source?.title ?? "",
                            calendars: calendars.map { CalendarInfo(id: $0.calendarIdentifier, title: $0.title) }.sorted { $0.title < $1.title })
        }.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    public func events(from start: Date, to end: Date, calendars: Set<String>?) async throws -> [CalendarEvent] {
        guard access == .granted else { throw MeetingError.calendarDenied }
        let chosen = calendars.map { ids in store.calendars(for: .event).filter { ids.contains($0.calendarIdentifier) } }
        if chosen?.isEmpty == true { return [] }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: chosen)
        return store.events(matching: predicate).map(Self.event)
    }

    private static func event(_ event: EKEvent) -> CalendarEvent {
        let attendees = (event.attendees ?? []).map { participant in
            participant.name ?? participant.url.absoluteString.replacingOccurrences(of: "mailto:", with: "")
        }
        let link = JoinLink.find(in: [event.url?.absoluteString, event.location, event.notes])
        return CalendarEvent(id: (event.eventIdentifier ?? UUID().uuidString) + "@" + String(Int(event.startDate.timeIntervalSince1970)),
                             title: event.title ?? "", start: event.startDate, end: event.endDate, isAllDay: event.isAllDay,
                             attendees: attendees, joinURL: link?.url, calendarID: event.calendar?.calendarIdentifier ?? "",
                             calendarName: event.calendar?.title ?? "", accountName: event.calendar?.source?.title ?? "")
    }
}

/// The calendars a meeting is matched against, chosen by the user and remembered.
@MainActor
public final class MeetingCalendars: ObservableObject {
    @Published public private(set) var access: CalendarAccess
    @Published public private(set) var accounts: [CalendarAccount] = []
    /// nil uses every calendar, including ones added later.
    @Published public var chosen: Set<String>? {
        didSet { defaults.set(chosen.map { Array($0).sorted() }, forKey: Self.chosenKey) }
    }
    @Published public private(set) var error: String?
    /// Whether meetings are matched with calendar events at all.
    @Published public var enabled: Bool {
        didSet { defaults.set(enabled, forKey: Self.enabledKey) }
    }
    private static let chosenKey = "meetingCalendars"
    private static let enabledKey = "meetingCalendarsEnabled"
    private let source: CalendarSource
    private let defaults: UserDefaults

    public init(source: CalendarSource, defaults: UserDefaults = .standard) {
        self.source = source
        self.defaults = defaults
        access = source.access
        chosen = (defaults.array(forKey: Self.chosenKey) as? [String]).map(Set.init)
        enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        source.onChange = { [weak self] in Task { await self?.refresh() } }
    }

    public func requestAccess() async {
        do {
            _ = try await source.requestAccess()
            error = nil
        } catch { self.error = error.localizedDescription }
        await refresh()
    }

    public func refresh() async {
        access = source.access
        guard access == .granted else { accounts = []; return }
        do {
            accounts = try await source.accounts()
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    /// The event a meeting starting now belongs to, if any.
    public func event(at now: Date = Date()) async -> CalendarEvent? {
        guard enabled, source.access == .granted,
              let events = try? await source.events(from: now, to: now + MeetingMatcher.lead, calendars: chosen) else { return nil }
        return MeetingMatcher.event(at: now, in: events)
    }
}
