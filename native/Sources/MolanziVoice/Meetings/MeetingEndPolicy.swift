import Foundation

/// Decides when a recorded meeting is over, or was left for another call. Fed once per tick with what was heard since the last one.
public struct MeetingEndPolicy: Equatable, Sendable {
    public struct Timing: Equatable, Sendable {
        /// After the meeting app released the microphone, the others must stay silent this long.
        /// Going from one call straight to the next takes 5 to 13 seconds, so the recording waits for that.
        public var afterRelease: TimeInterval = 15
        /// An app that takes the microphone again this long after releasing it is in another call.
        /// A shorter gap is a change of microphone or a reconnect.
        public var nextCall: TimeInterval = 3
        /// Both channels silent this long ends any meeting.
        public var silence: TimeInterval = 60
        /// Both channels silent this long after the meeting app quit.
        public var afterQuit: TimeInterval = 10
        /// A longer pause between ticks means the Mac slept; silence counts again from then.
        public var sleepGap: TimeInterval = 5
        public init() {}
    }

    public struct Signal: Equatable, Sendable {
        public var heardMe: Bool
        public var heardThem: Bool
        public var presence: MeetingPresence

        public init(heardMe: Bool, heardThem: Bool, presence: MeetingPresence) {
            self.heardMe = heardMe
            self.heardThem = heardThem
            self.presence = presence
        }
    }

    public enum Verdict: Equatable, Sendable {
        case goesOn
        case over
        /// Another call began, in the same app or in the given one.
        case nextCall(MeetingApp?)
    }

    public let timing: Timing
    /// Some apps release the microphone while the user is muted. A browser releases it only when the call is left.
    private let releasesWhenMuted: Bool
    private var lastTick: Date
    private var lastMe: Date
    private var lastThem: Date
    private var sawMicrophone = false
    private var releasedAt: Date?
    private var quitAt: Date?
    /// Ticks since the release, and those in which the others were heard.
    private var ticksAway = 0
    private var heardAway = 0

    public init(start: Date, app: MeetingApp? = nil, timing: Timing = Timing()) {
        self.timing = timing
        releasesWhenMuted = app?.isBrowser != true
        lastTick = start
        lastMe = start
        lastThem = start
    }

    public mutating func tick(_ now: Date, _ signal: Signal) -> Verdict {
        if now.timeIntervalSince(lastTick) > timing.sleepGap {
            lastMe = now
            lastThem = now
            releasedAt = releasedAt.map { _ in now }
            quitAt = quitAt.map { _ in now }
        }
        lastTick = now
        if signal.heardMe { lastMe = now }
        if signal.heardThem { lastThem = now }

        switch signal.presence.usesMicrophone {
        case true?:
            sawMicrophone = true
            defer { releasedAt = nil }
            // The others keep talking while the user is muted; between two calls it is mostly quiet.
            let muted = releasesWhenMuted && heardAway * 2 > ticksAway
            if let releasedAt, now.timeIntervalSince(releasedAt) >= timing.nextCall, !muted { return .nextCall(nil) }
        case false?:
            if sawMicrophone, releasedAt == nil {
                releasedAt = now
                ticksAway = 0
                heardAway = 0
            }
            ticksAway += 1
            if signal.heardThem { heardAway += 1 }
            if let releasedAt, now.timeIntervalSince(releasedAt) >= timing.nextCall, let other = signal.presence.otherCall {
                return .nextCall(other)
            }
        case nil:
            releasedAt = nil
        }
        if signal.presence.isRunning { quitAt = nil } else if quitAt == nil { quitAt = now }

        if let releasedAt, now.timeIntervalSince(max(releasedAt, lastThem)) >= timing.afterRelease { return .over }
        let quietSince = max(lastMe, lastThem)
        if let quitAt { return now.timeIntervalSince(max(quietSince, quitAt)) >= timing.afterQuit ? .over : .goesOn }
        return now.timeIntervalSince(quietSince) >= timing.silence ? .over : .goesOn
    }
}
