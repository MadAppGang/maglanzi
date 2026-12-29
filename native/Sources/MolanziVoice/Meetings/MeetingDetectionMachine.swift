import Foundation

/// Decides when to offer recording a meeting, from the apps that use the microphone and the passing of time.
/// It never reads a clock: every input carries its time, so the timing can be tested.
public struct MeetingDetectionMachine: Equatable, Sendable {
    public struct Timing: Equatable, Sendable {
        /// How long an app must keep the microphone before it counts as a meeting.
        public var activation: TimeInterval = 2
        /// A call ends after this long without any app using the microphone.
        public var callGap: TimeInterval = 60
        /// No offer at all for this long after the user dismissed one.
        public var cooldown: TimeInterval = 300
        public init() {}
    }

    public enum Input: Equatable, Sendable {
        /// Every app that uses the microphone right now, without Molanzi itself.
        case microphoneApps([MeetingApp])
        /// Molanzi dictates or records a meeting.
        case ownRecording(Bool)
        /// The user turned the offer down.
        case dismissed
        /// The user accepted the offer or started recording on their own.
        case handled
        /// The user never wants an offer for this app.
        case ignore(MeetingApp)
        case unignore(String)
        /// Only these apps, by id, get an offer; nil offers for every app.
        case listen(Set<String>?)
        case tick
    }

    public enum Output: Equatable, Sendable {
        case offer(MeetingApp)
    }

    private struct Active: Equatable, Sendable {
        var app: MeetingApp
        var since: Date
    }

    public let timing: Timing
    public private(set) var ignored: Set<String>
    /// The apps that may get an offer, by id; nil means every app.
    public private(set) var listened: Set<String>?
    /// The offer on screen; it disappears when the app releases the microphone before the user answers.
    public private(set) var offered: MeetingApp?
    private var active: [Active] = []
    private var ownRecording = false
    private var offeredThisCall = false
    private var lastHeard: Date?
    private var quietUntil: Date?

    public init(timing: Timing = Timing(), ignored: Set<String> = [], listened: Set<String>? = nil) {
        self.timing = timing
        self.ignored = ignored
        self.listened = listened
    }

    public var activeApps: [MeetingApp] { active.map(\.app) }

    public mutating func handle(_ input: Input, at now: Date) -> [Output] {
        switch input {
        case .microphoneApps(let apps):
            if !active.isEmpty || !apps.isEmpty { lastHeard = now }
            active = apps.reduce(into: []) { list, app in
                guard !list.contains(where: { $0.app.id == app.id }) else { return }
                list.append(active.first { $0.app.id == app.id } ?? Active(app: app, since: now))
            }
            if let offered, !active.contains(where: { $0.app.id == offered.id }) { self.offered = nil }
        case .ownRecording(let on):
            ownRecording = on
            // An app that took the microphone during our own recording waits its full time again.
            if !on {
                active = active.map { Active(app: $0.app, since: now) }
                // The recorded call was left before the recording ended, so the next use of the microphone is another call.
                if active.isEmpty { offeredThisCall = false }
            }
        case .dismissed:
            offered = nil
            quietUntil = now + timing.cooldown
        case .handled:
            offered = nil
            offeredThisCall = true
            lastHeard = now
        case .ignore(let app):
            guard app.canBeIgnored else { return [] }
            ignored.insert(app.id)
            if offered?.id == app.id { offered = nil }
        case .unignore(let id):
            ignored.remove(id)
        case .listen(let ids):
            listened = ids
            if let offered, ids.map({ !$0.contains(offered.id) }) ?? false { self.offered = nil }
        case .tick:
            return tick(now)
        }
        return []
    }

    private mutating func tick(_ now: Date) -> [Output] {
        if !active.isEmpty { lastHeard = now }
        if active.isEmpty, let lastHeard, now.timeIntervalSince(lastHeard) >= timing.callGap { offeredThisCall = false }
        guard !ownRecording, offered == nil, !offeredThisCall, quietUntil.map({ now >= $0 }) ?? true,
              let candidate = active.first(where: { now.timeIntervalSince($0.since) >= timing.activation
                  && (listened?.contains($0.app.id) ?? true)
                  && (!ignored.contains($0.app.id) || !$0.app.canBeIgnored) }) else { return [] }
        offered = candidate.app
        offeredThisCall = true
        return [.offer(candidate.app)]
    }
}
