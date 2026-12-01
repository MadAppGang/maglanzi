import Foundation

/// Decides when a recorded meeting is over. Fed once per tick with what was heard since the last one.
public struct MeetingEndPolicy: Equatable, Sendable {
    public struct Timing: Equatable, Sendable {
        /// After the meeting app released the microphone, the others must stay silent this long.
        public var afterRelease: TimeInterval = 5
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

    public let timing: Timing
    private var lastTick: Date
    private var lastMe: Date
    private var lastThem: Date
    private var sawMicrophone = false
    private var releasedAt: Date?
    private var quitAt: Date?

    public init(start: Date, timing: Timing = Timing()) {
        self.timing = timing
        lastTick = start
        lastMe = start
        lastThem = start
    }

    /// Returns true when the meeting is over.
    public mutating func tick(_ now: Date, _ signal: Signal) -> Bool {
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
            releasedAt = nil
        case false?:
            if sawMicrophone, releasedAt == nil { releasedAt = now }
        case nil:
            releasedAt = nil
        }
        if signal.presence.isRunning { quitAt = nil } else if quitAt == nil { quitAt = now }

        if let releasedAt, now.timeIntervalSince(max(releasedAt, lastThem)) >= timing.afterRelease { return true }
        let quietSince = max(lastMe, lastThem)
        if let quitAt { return now.timeIntervalSince(max(quietSince, quitAt)) >= timing.afterQuit }
        return now.timeIntervalSince(quietSince) >= timing.silence
    }
}
