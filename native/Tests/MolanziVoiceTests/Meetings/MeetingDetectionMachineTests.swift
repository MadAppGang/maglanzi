import XCTest
@testable import MolanziVoice

final class MeetingDetectionMachineTests: XCTestCase {
    private let zoom = MeetingApp(id: "us.zoom.xos", name: "zoom.us")
    private let chrome = MeetingApp(id: "com.google.Chrome", name: "Google Chrome")
    private let t0 = Date(timeIntervalSince1970: 1_000)

    private func at(_ seconds: TimeInterval) -> Date { t0 + seconds }

    /// Ticks every half second from `from` to `to` and returns every offer.
    private func run(_ machine: inout MeetingDetectionMachine, from: TimeInterval, to: TimeInterval) -> [MeetingDetectionMachine.Output] {
        stride(from: from, through: to, by: 0.5).flatMap { machine.handle(.tick, at: at($0)) }
    }

    func testOffersOnlyAfterTheMicrophoneStayedBusyTwoSeconds() {
        var machine = MeetingDetectionMachine()
        _ = machine.handle(.microphoneApps([zoom]), at: at(0))
        XCTAssertEqual(run(&machine, from: 0, to: 1.5), [])
        XCTAssertEqual(machine.handle(.tick, at: at(2)), [.offer(zoom)])
        XCTAssertEqual(machine.offered, zoom)
    }

    func testABriefUseOfTheMicrophoneIsNoMeeting() {
        var machine = MeetingDetectionMachine()
        _ = machine.handle(.microphoneApps([zoom]), at: at(0))
        _ = machine.handle(.tick, at: at(1))
        _ = machine.handle(.microphoneApps([]), at: at(1.5))
        XCTAssertEqual(run(&machine, from: 2, to: 10), [])
    }

    func testOneOfferPerCall() {
        var machine = MeetingDetectionMachine()
        _ = machine.handle(.microphoneApps([zoom]), at: at(0))
        XCTAssertEqual(run(&machine, from: 0, to: 3), [.offer(zoom)])
        _ = machine.handle(.handled, at: at(4))
        // Muting and unmuting within the call brings no second offer.
        _ = machine.handle(.microphoneApps([]), at: at(10))
        _ = machine.handle(.microphoneApps([zoom]), at: at(20))
        XCTAssertEqual(run(&machine, from: 20, to: 40), [])
    }

    func testANewCallAfterAMinuteOfSilenceIsOfferedAgain() {
        var machine = MeetingDetectionMachine()
        _ = machine.handle(.microphoneApps([zoom]), at: at(0))
        XCTAssertEqual(run(&machine, from: 0, to: 3), [.offer(zoom)])
        _ = machine.handle(.handled, at: at(4))
        _ = machine.handle(.microphoneApps([]), at: at(100))
        XCTAssertEqual(run(&machine, from: 100, to: 161), [])
        _ = machine.handle(.microphoneApps([zoom]), at: at(162))
        XCTAssertEqual(run(&machine, from: 162, to: 165), [.offer(zoom)])
    }

    func testDismissingSilencesOffersForFiveMinutes() {
        var machine = MeetingDetectionMachine()
        _ = machine.handle(.microphoneApps([zoom]), at: at(0))
        XCTAssertEqual(run(&machine, from: 0, to: 3), [.offer(zoom)])
        _ = machine.handle(.dismissed, at: at(4))
        XCTAssertNil(machine.offered)
        _ = machine.handle(.microphoneApps([]), at: at(5))
        // The call is over after a minute, but the cooldown still holds.
        XCTAssertEqual(run(&machine, from: 5, to: 70), [])
        _ = machine.handle(.microphoneApps([chrome]), at: at(70))
        XCTAssertEqual(run(&machine, from: 70, to: 303.5), [])
        XCTAssertEqual(machine.handle(.tick, at: at(304)), [.offer(chrome)])
    }

    func testIgnoredAppsAreNeverOffered() {
        var machine = MeetingDetectionMachine(ignored: [zoom.id])
        _ = machine.handle(.microphoneApps([zoom]), at: at(0))
        XCTAssertEqual(run(&machine, from: 0, to: 10), [])
    }

    func testIgnoringTheOfferedAppHidesTheOffer() {
        var machine = MeetingDetectionMachine()
        _ = machine.handle(.microphoneApps([zoom]), at: at(0))
        _ = run(&machine, from: 0, to: 3)
        _ = machine.handle(.ignore(zoom), at: at(3))
        XCTAssertNil(machine.offered)
        XCTAssertEqual(machine.ignored, [zoom.id])
        _ = machine.handle(.unignore(zoom.id), at: at(4))
        XCTAssertEqual(machine.ignored, [])
    }

    func testBrowsersCannotBeIgnored() {
        XCTAssertTrue(chrome.isBrowser)
        var machine = MeetingDetectionMachine(ignored: [chrome.id])
        _ = machine.handle(.ignore(chrome), at: at(0))
        _ = machine.handle(.microphoneApps([chrome]), at: at(0))
        XCTAssertEqual(run(&machine, from: 0, to: 3), [.offer(chrome)])
    }

    func testNoOfferWhileMolanziRecords() {
        var machine = MeetingDetectionMachine()
        _ = machine.handle(.ownRecording(true), at: at(0))
        _ = machine.handle(.microphoneApps([zoom]), at: at(0))
        XCTAssertEqual(run(&machine, from: 0, to: 30), [])
        // After the dictation, the app waits its full time again.
        _ = machine.handle(.ownRecording(false), at: at(30))
        XCTAssertEqual(run(&machine, from: 30.5, to: 31.5), [])
        XCTAssertEqual(machine.handle(.tick, at: at(32)), [.offer(zoom)])
    }

    func testTheOfferDisappearsWhenTheAppReleasesTheMicrophone() {
        var machine = MeetingDetectionMachine()
        _ = machine.handle(.microphoneApps([zoom]), at: at(0))
        _ = run(&machine, from: 0, to: 3)
        _ = machine.handle(.microphoneApps([]), at: at(5))
        XCTAssertNil(machine.offered)
    }

    func testAppsKeepTheirStartWhenTheListChanges() {
        var machine = MeetingDetectionMachine()
        _ = machine.handle(.microphoneApps([zoom]), at: at(0))
        _ = machine.handle(.microphoneApps([chrome, zoom, zoom]), at: at(1.5))
        XCTAssertEqual(machine.activeApps, [chrome, zoom])
        XCTAssertEqual(machine.handle(.tick, at: at(2)), [.offer(zoom)])
    }

    func testOutermostAppOfAHelperProcess() {
        XCTAssertEqual(MeetingApp.outermostAppPath("/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"),
                       "/Applications/Google Chrome.app")
        XCTAssertNil(MeetingApp.outermostAppPath("/usr/bin/sox"))
    }

    func testACallJoinedSoonAfterARecordingEndedIsOffered() {
        var machine = MeetingDetectionMachine()
        _ = machine.handle(.microphoneApps([chrome]), at: at(0))
        XCTAssertEqual(run(&machine, from: 0, to: 3), [.offer(chrome)])
        _ = machine.handle(.handled, at: at(4))
        _ = machine.handle(.ownRecording(true), at: at(4))
        _ = machine.handle(.microphoneApps([]), at: at(100))
        _ = machine.handle(.ownRecording(false), at: at(115))
        _ = machine.handle(.microphoneApps([chrome]), at: at(120))
        XCTAssertEqual(run(&machine, from: 120, to: 125), [.offer(chrome)])
    }

    func testStoppingARecordingDuringTheCallBringsNoOffer() {
        var machine = MeetingDetectionMachine()
        _ = machine.handle(.microphoneApps([chrome]), at: at(0))
        XCTAssertEqual(run(&machine, from: 0, to: 3), [.offer(chrome)])
        _ = machine.handle(.handled, at: at(4))
        _ = machine.handle(.ownRecording(true), at: at(4))
        _ = machine.handle(.ownRecording(false), at: at(50))
        XCTAssertEqual(run(&machine, from: 50, to: 90), [])
    }
}
