import XCTest
@testable import MolanziVoice

@MainActor
final class MeetingDetectorListTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "meeting-detector-\(UUID().uuidString)"

    override func setUp() async throws { defaults = UserDefaults(suiteName: suite) }
    override func tearDown() async throws { defaults.removePersistentDomain(forName: suite) }

    func testListensToTheSuggestedAppsAndRemembersChanges() {
        let detector = MeetingDetector(defaults: defaults)
        XCTAssertEqual(detector.listenedApps, MeetingDetector.suggestedApps)
        let aside = MeetingApp(id: "at.studio.AsideBrowser", name: "Aside")
        detector.noticed([aside, MeetingApp(id: "us.zoom.xos", name: "zoom.us")])
        XCTAssertEqual(detector.recentApps, [aside])

        detector.setListening(aside, true)
        detector.setListening(MeetingApp(id: "com.tinyspeck.slackmacgap", name: "Slack"), false)
        XCTAssertEqual(detector.recentApps.map(\.id), ["com.tinyspeck.slackmacgap"])

        let reopened = MeetingDetector(defaults: defaults)
        XCTAssertTrue(reopened.listenedApps.contains(aside))
        XCTAssertFalse(reopened.listenedApps.contains { $0.id == "com.tinyspeck.slackmacgap" })
        XCTAssertEqual(reopened.recentApps.map(\.id), ["com.tinyspeck.slackmacgap"])
    }

    func testIgnoringTakesAnAppOffTheList() {
        let detector = MeetingDetector(defaults: defaults)
        let zoom = MeetingApp(id: "us.zoom.xos", name: "Zoom")
        detector.ignore(zoom)
        XCTAssertFalse(detector.listenedApps.contains(zoom))
        XCTAssertEqual(detector.ignoredApps, [zoom])
        detector.unignore(zoom.id)
        XCTAssertTrue(detector.listenedApps.contains(zoom))
        XCTAssertEqual(detector.ignoredApps, [])
    }

    func testAppsIgnoredBeforeTheListStayOff() {
        defaults.set(["us.zoom.xos": "Zoom"], forKey: "meetingIgnoredApps")
        let detector = MeetingDetector(defaults: defaults)
        XCTAssertFalse(detector.listenedApps.contains { $0.id == "us.zoom.xos" })
    }

    func testOnlyListenedAppsGetAnOffer() {
        let start = Date(timeIntervalSince1970: 0)
        let zoom = MeetingApp(id: "us.zoom.xos", name: "Zoom"), other = MeetingApp(id: "x.y", name: "Other")
        var machine = MeetingDetectionMachine(listened: ["us.zoom.xos"])
        _ = machine.handle(.microphoneApps([other]), at: start)
        XCTAssertEqual(machine.handle(.tick, at: start + 5), [])
        _ = machine.handle(.microphoneApps([other, zoom]), at: start + 5)
        XCTAssertEqual(machine.handle(.tick, at: start + 8), [.offer(zoom)])
        _ = machine.handle(.listen([]), at: start + 9)
        XCTAssertNil(machine.offered)
    }
}

@MainActor
final class MeetingCalendarSwitchTests: XCTestCase {
    private final class Source: CalendarSource {
        var onChange: (() -> Void)?
        var access: CalendarAccess { .granted }
        func requestAccess() async throws -> Bool { true }
        func accounts() async throws -> [CalendarAccount] { [] }
        func events(from start: Date, to end: Date, calendars: Set<String>?) async throws -> [CalendarEvent] {
            [CalendarEvent(id: "e", title: "Sync", start: start - 60, end: start + 600)]
        }
    }

    func testTurnedOffCalendarsMatchNoEvent() async {
        let suite = "meeting-calendars-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let calendars = MeetingCalendars(source: Source(), defaults: defaults)
        XCTAssertTrue(calendars.enabled)
        let event = await calendars.event()
        XCTAssertEqual(event?.title, "Sync")
        calendars.enabled = false
        let none = await calendars.event()
        XCTAssertNil(none)
        XCTAssertFalse(MeetingCalendars(source: Source(), defaults: defaults).enabled)
    }

    func testRemovedMacCalendarsAreNeitherListedNorRead() async {
        let suite = "meeting-calendars-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let calendars = MeetingCalendars(source: Source(), defaults: defaults)
        calendars.useMac = false
        await calendars.refresh()
        let none = await calendars.event()
        XCTAssertNil(none)
        XCTAssertFalse(MeetingCalendars(source: Source(), defaults: defaults).useMac)
        await calendars.requestAccess()
        XCTAssertTrue(calendars.useMac)
        let event = await calendars.event()
        XCTAssertEqual(event?.title, "Sync")
    }
}
