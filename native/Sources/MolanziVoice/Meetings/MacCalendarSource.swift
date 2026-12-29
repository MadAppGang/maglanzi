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
            let address = participant.url.absoluteString.replacingOccurrences(of: "mailto:", with: "")
            return (name: participant.name ?? address, email: EmailAddress.normalized(address) ?? "")
        }
        let link = JoinLink.find(in: [event.url?.absoluteString, event.location, event.notes])
        return CalendarEvent(id: (event.eventIdentifier ?? UUID().uuidString) + "@" + String(Int(event.startDate.timeIntervalSince1970)),
                             title: event.title ?? "", start: event.startDate, end: event.endDate, isAllDay: event.isAllDay,
                             attendees: attendees.map(\.name), attendeeEmails: attendees.map(\.email), joinURL: link?.url, calendarID: event.calendar?.calendarIdentifier ?? "",
                             calendarName: event.calendar?.title ?? "", accountName: event.calendar?.source?.title ?? "")
    }
}

/// The calendars a meeting is matched against, chosen by the user and remembered:
/// the ones macOS knows, and those of Google accounts signed in to inside Molanzi.
@MainActor
public final class MeetingCalendars: ObservableObject {
    /// Access to the calendars macOS knows.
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
    /// Whether the calendars macOS knows are read; off leaves only Google accounts.
    @Published public var useMac: Bool {
        didSet {
            defaults.set(useMac, forKey: Self.useMacKey)
            Task { await refresh() }
        }
    }
    /// Google accounts whose sign-in ended and must be renewed.
    @Published public private(set) var googleExpired: Set<String> = []
    @Published public private(set) var signingIn = false
    private static let chosenKey = "meetingCalendars"
    private static let enabledKey = "meetingCalendarsEnabled"
    private static let useMacKey = "meetingCalendarsUseMac"
    private let source: CalendarSource
    public let google: GoogleCalendarSource?
    private let defaults: UserDefaults

    public init(source: CalendarSource, google: GoogleCalendarSource? = nil, defaults: UserDefaults = .standard) {
        self.source = source
        self.google = google
        self.defaults = defaults
        access = source.access
        chosen = (defaults.array(forKey: Self.chosenKey) as? [String]).map(Set.init)
        enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        useMac = defaults.object(forKey: Self.useMacKey) as? Bool ?? true
        source.onChange = { [weak self] in Task { await self?.refresh() } }
    }

    public func requestAccess() async {
        if !useMac { useMac = true }
        do {
            _ = try await source.requestAccess()
            error = nil
        } catch { self.error = error.localizedDescription }
        await refresh()
    }

    /// Whether Google accounts are listed, so the calendars section has something to show without macOS access.
    public var hasGoogleAccounts: Bool { !(google?.emails.isEmpty ?? true) }

    public func refresh() async {
        access = source.access
        var found: [CalendarAccount] = []
        var problems: [String] = []
        if useMac, access == .granted {
            do { found = try await source.accounts() } catch { problems.append(error.localizedDescription) }
        }
        if let google {
            let (googleAccounts, googleErrors) = await google.accounts()
            found += googleAccounts
            problems += googleErrors
            googleExpired = google.expired
        }
        accounts = found
        error = problems.isEmpty ? nil : problems.joined(separator: "\n")
    }

    /// Signs in to a Google account in the browser; with an address, renews that account's sign-in.
    public func signInToGoogle(_ email: String? = nil) async {
        guard let google, !signingIn else { return }
        signingIn = true
        defer { signingIn = false }
        do {
            let added = try await google.signIn(hint: email)
            // A calendar chosen one by one stays that way; a new account's calendars join the choice.
            await refresh()
            if var picked = chosen, email == nil {
                let fresh = accounts.first { $0.id == GoogleCalendarSource.idPrefix + added }?.calendars.map(\.id) ?? []
                picked.formUnion(fresh)
                chosen = picked
            }
        } catch {
            if (error as NSError).domain == "com.apple.AuthenticationServices.WebAuthenticationSession", (error as NSError).code == 1 { return }
            self.error = error.localizedDescription
        }
    }

    public func removeGoogle(_ email: String) async {
        guard let google else { return }
        await google.remove(email)
        if let picked = chosen {
            chosen = picked.filter { !$0.hasPrefix(GoogleCalendarSource.calendarID(email, "")) }
        }
        await refresh()
    }

    /// The event a meeting starting now belongs to, if any; `last` is the one of the call just left for it.
    public func event(at now: Date = Date(), after last: CalendarEvent? = nil) async -> CalendarEvent? {
        guard enabled else { return nil }
        var events: [CalendarEvent] = []
        if useMac, source.access == .granted {
            let mac = chosen.map { $0.filter { !$0.hasPrefix(GoogleCalendarSource.idPrefix) } }
            events += (try? await source.events(from: now, to: now + MeetingMatcher.lead, calendars: mac)) ?? []
        }
        if let google {
            events += await google.events(from: now, to: now + MeetingMatcher.lead, calendars: chosen)
        }
        return MeetingMatcher.event(at: now, in: events, after: last)
    }
}
