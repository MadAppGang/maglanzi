import Foundation

/// A calendar event as far as a meeting needs it.
public struct CalendarEvent: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var title: String
    public var start: Date
    public var end: Date
    public var isAllDay: Bool
    /// Names, or addresses when a name is unknown.
    public var attendees: [String]
    /// The address of each attendee, in the same order; empty when unknown. nil in events saved without addresses.
    public var attendeeEmails: [String]?
    public var joinURL: URL?
    public var calendarID: String
    public var calendarName: String
    /// The account the calendar belongs to, such as a Google address.
    public var accountName: String

    public init(id: String, title: String, start: Date, end: Date, isAllDay: Bool = false, attendees: [String] = [], attendeeEmails: [String]? = nil, joinURL: URL? = nil,
                calendarID: String = "", calendarName: String = "", accountName: String = "") {
        self.id = id
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.attendees = attendees
        self.attendeeEmails = attendeeEmails
        self.joinURL = joinURL
        self.calendarID = calendarID
        self.calendarName = calendarName
        self.accountName = accountName
    }

    /// Looks like a meeting rather than a reminder in a calendar.
    public var isMeetingLike: Bool { !attendees.isEmpty || joinURL != nil }
}

public struct CalendarInfo: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String
    public var title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }
}

/// The calendars of one account, so the user can choose per account.
public struct CalendarAccount: Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var calendars: [CalendarInfo]

    public init(id: String, name: String, calendars: [CalendarInfo]) {
        self.id = id
        self.name = name
        self.calendars = calendars
    }
}

public enum CalendarAccess: Equatable, Sendable {
    case notDetermined, granted, denied
}

/// Where calendar events come from: the calendars macOS knows, or an online service with its own accounts.
@MainActor
public protocol CalendarSource: AnyObject {
    var access: CalendarAccess { get }
    /// Asks the user once; returns whether events can be read.
    func requestAccess() async throws -> Bool
    func accounts() async throws -> [CalendarAccount]
    /// Events that overlap the window; nil calendars means all of them.
    func events(from start: Date, to end: Date, calendars: Set<String>?) async throws -> [CalendarEvent]
    /// Called on the main thread when calendars or events change.
    var onChange: (() -> Void)? { get set }
}

/// The meeting link in an event.
public enum JoinLink {
    public enum Service: String, Sendable { case zoom, meet, teams, webex }

    private static let patterns: [(Service, String)] = [
        (.zoom, #"https://(?:[\w-]+\.)*zoom(?:gov)?\.(?:us|com)/(?:j|my|w|s|wc/join)/[^\s<>"')\]]+"#),
        (.meet, #"https://meet\.google\.com/[a-z]{3,4}-[a-z]{4}-[a-z]{3,4}(?:\?[^\s<>"')\]]*)?"#),
        (.teams, #"https://teams\.(?:microsoft|live)\.com/(?:l/meetup-join|meet)/[^\s<>"')\]]+"#),
        (.webex, #"https://(?:[\w-]+\.)*webex\.com/(?:meet|join|[\w-]+/j\.php|[\w-]+/(?:meet|join))[^\s<>"')\]]*"#)
    ]

    /// The first meeting link in the texts, searched in order.
    public static func find(in texts: [String?]) -> (url: URL, service: Service)? {
        for text in texts.compactMap({ $0 }) where !text.isEmpty {
            let matches = patterns.compactMap { service, pattern in
                text.range(of: pattern, options: [.regularExpression, .caseInsensitive]).map { (range: $0, service: service) }
            }
            if let first = matches.min(by: { $0.range.lowerBound < $1.range.lowerBound }),
               let url = URL(string: trimmed(String(text[first.range]))) { return (url, first.service) }
        }
        return nil
    }

    /// Sentence punctuation that follows a link is not part of it.
    private static func trimmed(_ link: String) -> String {
        var link = link
        while let last = link.last, ".,;:!?".contains(last) { link.removeLast() }
        return link
    }
}

/// Picks the calendar event a meeting that starts now belongs to.
public enum MeetingMatcher {
    /// Events starting this soon still count.
    public static let lead: TimeInterval = 300

    public static func event(at now: Date, in events: [CalendarEvent]) -> CalendarEvent? {
        let timed = events.filter { !$0.isAllDay }
        let running = timed.filter { $0.start <= now && now < $0.end }
        if !running.isEmpty {
            // The most recently started one is the meeting just joined.
            return running.max { rank($0, $1, newer: true) }
        }
        let upcoming = timed.filter { $0.start > now && $0.start.timeIntervalSince(now) <= lead }
        return upcoming.max { rank($0, $1, newer: false) }
    }

    /// The event of a call joined right after leaving another: a different meeting when there is one,
    /// also while the slot of the last one still runs.
    public static func event(at now: Date, in events: [CalendarEvent], after last: CalendarEvent?) -> CalendarEvent? {
        let next = event(at: now, in: events.filter { $0.id != last?.id && $0.isMeetingLike })
        return next ?? event(at: now, in: events)
    }

    /// Whether `a` ranks below `b`: meeting-like events first, then by start.
    private static func rank(_ a: CalendarEvent, _ b: CalendarEvent, newer: Bool) -> Bool {
        if a.isMeetingLike != b.isMeetingLike { return !a.isMeetingLike }
        return newer ? a.start < b.start : a.start > b.start
    }
}
