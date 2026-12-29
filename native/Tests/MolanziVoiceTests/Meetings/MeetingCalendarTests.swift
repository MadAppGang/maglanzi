import XCTest
@testable import MolanziVoice

final class MeetingCalendarTests: XCTestCase {
    func testFindsZoomMeetTeamsAndWebexLinks() {
        let cases: [(String, String, JoinLink.Service)] = [
            ("Join: https://us02web.zoom.us/j/81234567890?pwd=abcDEF.1 (passcode 123)", "https://us02web.zoom.us/j/81234567890?pwd=abcDEF.1", .zoom),
            ("Google Meet joining info\nVideo call link: https://meet.google.com/abc-defg-hij.", "https://meet.google.com/abc-defg-hij", .meet),
            ("<https://teams.microsoft.com/l/meetup-join/19%3ameeting_x%40thread.v2/0?context=%7b%7d>",
             "https://teams.microsoft.com/l/meetup-join/19%3ameeting_x%40thread.v2/0?context=%7b%7d", .teams),
            ("Webex: https://acme.webex.com/meet/jane.doe", "https://acme.webex.com/meet/jane.doe", .webex),
            ("https://acme.webex.com/acme/j.php?MTID=m123", "https://acme.webex.com/acme/j.php?MTID=m123", .webex)
        ]
        for (text, url, service) in cases {
            let link = JoinLink.find(in: [text])
            XCTAssertEqual(link?.url.absoluteString, url, text)
            XCTAssertEqual(link?.service, service, text)
        }
    }

    func testTheEventAddressComesBeforeLocationAndNotes() {
        let link = JoinLink.find(in: [nil, "Room 4 / https://meet.google.com/aaa-bbbb-ccc", "https://zoom.us/j/1"])
        XCTAssertEqual(link?.service, .meet)
        XCTAssertNil(JoinLink.find(in: ["https://example.com/j/123", nil, ""]))
    }

    func testTheFirstLinkInATextWins() {
        XCTAssertEqual(JoinLink.find(in: ["Backup https://zoom.us/j/9 or main https://meet.google.com/aaa-bbbb-ccc"])?.service, .zoom)
    }

    private let now = Date(timeIntervalSince1970: 100_000)

    private func event(_ id: String, from start: TimeInterval, to end: TimeInterval, attendees: [String] = [], link: Bool = false,
                       allDay: Bool = false) -> CalendarEvent {
        CalendarEvent(id: id, title: id, start: now + start, end: now + end, isAllDay: allDay, attendees: attendees,
                      joinURL: link ? URL(string: "https://zoom.us/j/1") : nil)
    }

    func testPicksTheRunningEvent() {
        let events = [event("past", from: -7_200, to: -3_600), event("now", from: -600, to: 1_200, attendees: ["Ann"])]
        XCTAssertEqual(MeetingMatcher.event(at: now, in: events)?.id, "now")
    }

    func testPrefersMeetingsOverPlainBlocks() {
        let events = [event("focus", from: -60, to: 3_600), event("call", from: -1_800, to: 1_800, link: true)]
        XCTAssertEqual(MeetingMatcher.event(at: now, in: events)?.id, "call")
    }

    func testAmongMeetingsTheLatestStartedWins() {
        let events = [event("long", from: -3_600, to: 3_600, attendees: ["A"]), event("joined", from: -120, to: 1_800, attendees: ["B"])]
        XCTAssertEqual(MeetingMatcher.event(at: now, in: events)?.id, "joined")
    }

    func testFallsBackToAnEventStartingWithinFiveMinutes() {
        let events = [event("later", from: 900, to: 2_700, attendees: ["A"]), event("soon", from: 240, to: 2_000),
                      event("sooner", from: 120, to: 2_000)]
        XCTAssertEqual(MeetingMatcher.event(at: now, in: events)?.id, "sooner")
        XCTAssertNil(MeetingMatcher.event(at: now, in: [event("later", from: 301, to: 2_000)]))
    }

    func testSkipsAllDayEvents() {
        XCTAssertNil(MeetingMatcher.event(at: now, in: [event("holiday", from: -36_000, to: 50_000, attendees: ["A"], allDay: true)]))
    }

    func testAnEndingEventNoLongerCounts() {
        XCTAssertNil(MeetingMatcher.event(at: now, in: [event("done", from: -3_600, to: 0)]))
    }

    func testMeetingTitles() {
        XCTAssertEqual(Meeting.title(event: event("Weekly sync", from: 0, to: 1), app: nil), "Weekly sync")
        XCTAssertEqual(Meeting.title(event: event(" ", from: 0, to: 1), app: MeetingApp(id: "us.zoom.xos", name: "zoom.us")), "Meeting in zoom.us")
        XCTAssertEqual(Meeting.title(event: nil, app: nil), "Meeting")
    }

    func testTheNextCallIsADifferentMeeting() {
        let last = event("last", from: -1_800, to: 1_800, attendees: ["A"])
        // Joined two minutes early, while the last meeting's slot still runs.
        let next = event("next", from: 120, to: 3_600, attendees: ["B"])
        let block = event("block", from: -7_200, to: 7_200)
        XCTAssertEqual(MeetingMatcher.event(at: now, in: [last, next, block], after: last)?.id, "next")
        // Without another meeting it is the same one joined again.
        XCTAssertEqual(MeetingMatcher.event(at: now, in: [last, block], after: last)?.id, "last")
        XCTAssertEqual(MeetingMatcher.event(at: now, in: [last, next], after: nil)?.id, "last")
    }
}
