import Foundation

/// Counts only physical device activity; polling, heartbeats and host-synthesized keys do not extend the idle deadline.
struct HeartbeatIdleTimer {
    private(set) var timeout: TimeInterval?
    private var lastActivity: TimeInterval = 0
    private var held = Set<Int>()

    mutating func configure(timeout: TimeInterval?, at now: TimeInterval) {
        self.timeout = timeout.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        lastActivity = now
    }

    var hasHeldControls: Bool { !held.isEmpty }

    mutating func restart(at now: TimeInterval) { lastActivity = now }

    mutating func reset(at now: TimeInterval) {
        lastActivity = now
        held.removeAll()
    }

    mutating func receive(_ event: VendorKeyEvent, at now: TimeInterval) {
        guard (0..<6).contains(event.index) else { return }
        if event.pressed {
            lastActivity = now
            if event.index < 4 { held.insert(event.index) }
        } else if held.remove(event.index) != nil {
            // Holding a key counts as activity; the full idle time starts from the release.
            lastActivity = now
        }
    }

    func expired(at now: TimeInterval) -> Bool {
        guard let timeout, held.isEmpty else { return false }
        return now - lastActivity >= timeout
    }
}
