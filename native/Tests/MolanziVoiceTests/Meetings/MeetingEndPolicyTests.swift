import XCTest
@testable import MolanziVoice

final class MeetingEndPolicyTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 5_000)
    private let inCall = MeetingPresence(usesMicrophone: true, isRunning: true)
    private let released = MeetingPresence(usesMicrophone: false, isRunning: true)
    private let quit = MeetingPresence(usesMicrophone: false, isRunning: false)
    private let unknown = MeetingPresence(usesMicrophone: nil, isRunning: true)

    /// Ticks every half second and returns the first second at which the meeting ended.
    private func run(_ policy: inout MeetingEndPolicy, from: TimeInterval, to: TimeInterval,
                     me: Bool = false, them: Bool = false, presence: MeetingPresence) -> TimeInterval? {
        for second in stride(from: from, through: to, by: 0.5) {
            let signal = MeetingEndPolicy.Signal(heardMe: me, heardThem: them, presence: presence)
            if policy.tick(t0 + second, signal) == .over { return second }
        }
        return nil
    }

    func testEndsFifteenSecondsAfterTheAppReleasedTheMicrophoneAndTheOthersWentQuiet() {
        var policy = MeetingEndPolicy(start: t0)
        XCTAssertNil(run(&policy, from: 0.5, to: 30, me: true, them: true, presence: inCall))
        // The others still talk for a moment after the app released the microphone.
        XCTAssertNil(run(&policy, from: 30.5, to: 32, them: true, presence: released))
        XCTAssertEqual(run(&policy, from: 32.5, to: 60, presence: released), 47)
    }

    func testAReleaseCountsOnlyAfterTheAppHadTheMicrophone() {
        var policy = MeetingEndPolicy(start: t0)
        XCTAssertNil(run(&policy, from: 0.5, to: 30, me: true, presence: released))
    }

    func testEndsAfterAMinuteOfSilenceOnBothChannels() {
        var policy = MeetingEndPolicy(start: t0)
        XCTAssertNil(run(&policy, from: 0.5, to: 10, me: true, presence: unknown))
        XCTAssertNil(run(&policy, from: 10.5, to: 40, them: true, presence: unknown))
        XCTAssertEqual(run(&policy, from: 40.5, to: 200, presence: unknown), 100)
    }

    func testOneTalkingChannelKeepsTheMeetingGoing() {
        var policy = MeetingEndPolicy(start: t0)
        XCTAssertNil(run(&policy, from: 0.5, to: 300, me: true, presence: unknown))
    }

    func testEndsTenSecondsAfterTheMeetingAppQuit() {
        var policy = MeetingEndPolicy(start: t0)
        XCTAssertNil(run(&policy, from: 0.5, to: 20, me: true, presence: unknown))
        XCTAssertEqual(run(&policy, from: 20.5, to: 100, presence: MeetingPresence(usesMicrophone: nil, isRunning: false)), 30.5)
    }

    func testQuittingWhileTheOthersStillPlayWaitsForSilence() {
        var policy = MeetingEndPolicy(start: t0)
        XCTAssertNil(run(&policy, from: 0.5, to: 10, presence: inCall))
        XCTAssertNil(run(&policy, from: 10.5, to: 12, them: true, presence: MeetingPresence(usesMicrophone: nil, isRunning: false)))
        // Quitting is noticed at 10.5 and the others go quiet after 12.
        XCTAssertEqual(run(&policy, from: 12.5, to: 100, presence: quit), 22)
    }

    func testSleepRestartsTheSilenceWindows() {
        var policy = MeetingEndPolicy(start: t0)
        XCTAssertNil(run(&policy, from: 0.5, to: 50, presence: unknown))
        // The Mac slept for ten minutes: the 50 quiet seconds before do not count.
        XCTAssertNil(run(&policy, from: 650, to: 709.5, presence: unknown))
        XCTAssertEqual(run(&policy, from: 710, to: 800, presence: unknown), 710)
    }

    private let browser = MeetingApp(id: "com.google.Chrome", name: "Google Chrome")
    private let zoom = MeetingApp(id: "us.zoom.xos", name: "zoom.us")

    /// Talks for 30 seconds, releases the microphone for `gap` seconds, takes it again; returns the verdict on that moment.
    private func retake(after gap: TimeInterval, app: MeetingApp?, them: (TimeInterval) -> Bool = { _ in false }) -> MeetingEndPolicy.Verdict {
        var policy = MeetingEndPolicy(start: t0, app: app)
        XCTAssertNil(run(&policy, from: 0.5, to: 30, me: true, them: true, presence: inCall))
        for away in stride(from: 0.5, to: gap + 0.5, by: 0.5) {
            let signal = MeetingEndPolicy.Signal(heardMe: false, heardThem: them(away), presence: released)
            XCTAssertEqual(policy.tick(t0 + 30 + away, signal), .goesOn)
        }
        return policy.tick(t0 + 30.5 + gap, MeetingEndPolicy.Signal(heardMe: false, heardThem: false, presence: inCall))
    }

    func testTakingTheMicrophoneAgainIsTheNextCall() {
        for gap in [5.5, 6, 13] { XCTAssertEqual(retake(after: gap, app: browser), .nextCall(nil)) }
        XCTAssertEqual(retake(after: 5.5, app: zoom), .nextCall(nil))
    }

    func testABriefReleaseIsTheSameCall() {
        XCTAssertEqual(retake(after: 1.5, app: browser), .goesOn)
    }

    func testUnmutingIsTheSameCall() {
        // The others talk most of the time while the user is muted.
        XCTAssertEqual(retake(after: 10, app: zoom) { $0 < 8 }, .goesOn)
        // A sound on leaving a call is not talk, and a browser keeps the microphone while muted.
        XCTAssertEqual(retake(after: 10, app: zoom) { $0 < 2 }, .nextCall(nil))
        XCTAssertEqual(retake(after: 10, app: browser) { $0 < 8 }, .nextCall(nil))
    }

    func testACallInAnotherAppIsTheNextCall() {
        var policy = MeetingEndPolicy(start: t0, app: browser)
        var away = released
        away.otherCall = zoom
        var both = inCall
        both.otherCall = zoom
        // Another app using the microphone during the call changes nothing.
        XCTAssertNil(run(&policy, from: 0.5, to: 30, me: true, presence: both))
        for second in stride(from: 30.5, to: 33.5, by: 0.5) {
            XCTAssertEqual(policy.tick(t0 + second, .init(heardMe: false, heardThem: true, presence: away)), .goesOn)
        }
        XCTAssertEqual(policy.tick(t0 + 33.5, .init(heardMe: false, heardThem: true, presence: away)), .nextCall(zoom))
    }
}
