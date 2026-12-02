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
            if policy.tick(t0 + second, signal) { return second }
        }
        return nil
    }

    func testEndsFiveSecondsAfterTheAppReleasedTheMicrophoneAndTheOthersWentQuiet() {
        var policy = MeetingEndPolicy(start: t0)
        XCTAssertNil(run(&policy, from: 0.5, to: 30, me: true, them: true, presence: inCall))
        // The others still talk for a moment after the app released the microphone.
        XCTAssertNil(run(&policy, from: 30.5, to: 32, them: true, presence: released))
        XCTAssertEqual(run(&policy, from: 32.5, to: 60, presence: released), 37)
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
        // The release is noticed at 12.5 and ends the meeting five quiet seconds later, before the ten after quitting.
        XCTAssertEqual(run(&policy, from: 12.5, to: 100, presence: quit), 17.5)
    }

    func testSleepRestartsTheSilenceWindows() {
        var policy = MeetingEndPolicy(start: t0)
        XCTAssertNil(run(&policy, from: 0.5, to: 50, presence: unknown))
        // The Mac slept for ten minutes: the 50 quiet seconds before do not count.
        XCTAssertNil(run(&policy, from: 650, to: 709.5, presence: unknown))
        XCTAssertEqual(run(&policy, from: 710, to: 800, presence: unknown), 710)
    }
}
