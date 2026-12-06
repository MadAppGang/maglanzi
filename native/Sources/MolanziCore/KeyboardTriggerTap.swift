import CoreGraphics
import Foundation
import OSLog

/// Trigger signals from the tap thread, waiting for the device worker. Every member is lock-protected.
final class KeyboardInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var signals: [KeyboardTriggerSignal] = []
    private var wake: (@Sendable () -> Void)?

    /// Called after each push, outside the lock, so the worker can pick the signals up without waiting for its next turn.
    func onPush(_ wake: @escaping @Sendable () -> Void) {
        lock.lock(); self.wake = wake; lock.unlock()
    }

    func push(_ new: [KeyboardTriggerSignal]) {
        guard !new.isEmpty else { return }
        lock.lock()
        signals += new
        let wake = self.wake
        lock.unlock()
        wake?()
    }

    func drain() -> [KeyboardTriggerSignal] {
        lock.lock(); defer { lock.unlock() }
        let result = signals
        signals.removeAll()
        return result
    }
}

/// The keyboard tap as the service sees it, so tests can replace it.
protocol KeyboardTriggerTapping: AnyObject {
    /// Watches exactly these triggers; an empty list stops the tap.
    func arm(_ triggers: [KeyboardTrigger])
    /// The tap is installed and enabled.
    var isRunning: Bool { get }
    /// Why the tap is not running, or what interrupted it.
    var error: String? { get }
    /// Removes the tap for good; triggers that were down are released.
    func stop()
}

/// An active session event tap that consumes mapped combinations and reports trigger gestures.
///
/// It runs on its own thread and run loop: the device worker can block for over a second inside a query,
/// and a tap that does not answer in time is disabled by the system.
/// It lets this app's own events through, and never logs key content.
final class KeyboardTriggerTap: KeyboardTriggerTapping, @unchecked Sendable {
    static let permissionMessage = "Keyboard triggers need Accessibility and Input Monitoring permission."
    private static let retrySeconds: TimeInterval = 2

    private let log = Logger(subsystem: "com.madappgang.molanzi", category: "keyboard-triggers")
    private let inbox: KeyboardInbox
    private let ownProcess = Int64(getpid())
    private let clock: () -> TimeInterval
    private let lock = NSLock()
    // Guarded by lock: the tap thread reads them inside the callback, the worker changes them.
    private var filter = KeyboardChordFilter()
    private var tap: CFMachPort?
    private var runLoop: CFRunLoop?
    private var thread: Thread?
    private var failure: String?
    private var nextAttempt: TimeInterval = 0

    init(inbox: KeyboardInbox, clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.inbox = inbox
        self.clock = clock
    }

    deinit { stop() }

    var isRunning: Bool {
        lock.lock(); defer { lock.unlock() }
        guard let tap else { return false }
        return CFMachPortIsValid(tap) && CGEvent.tapIsEnabled(tap: tap)
    }

    var error: String? {
        lock.lock(); defer { lock.unlock() }
        return failure
    }

    func arm(_ triggers: [KeyboardTrigger]) {
        lock.lock()
        let released = filter.update(triggers: triggers)
        let installed = tap != nil
        lock.unlock()
        inbox.push(released)
        if triggers.isEmpty {
            stop()
            return
        }
        if installed {
            ensureEnabled()
        } else if clock() >= nextAttempt {
            nextAttempt = clock() + Self.retrySeconds
            start()
        }
    }

    func stop() {
        lock.lock()
        let loop = runLoop
        let port = tap
        tap = nil
        runLoop = nil
        thread = nil
        let released = filter.reset()
        failure = nil
        lock.unlock()
        inbox.push(released)
        if let port { CFMachPortInvalidate(port) }
        if let loop { CFRunLoopStop(loop) }
    }

    private func ensureEnabled() {
        lock.lock()
        guard let tap, !CGEvent.tapIsEnabled(tap: tap) else { lock.unlock(); return }
        let released = filter.reset()
        lock.unlock()
        inbox.push(released)
        CGEvent.tapEnable(tap: tap, enable: true)
        let enabled = CGEvent.tapIsEnabled(tap: tap)
        lock.lock()
        failure = enabled ? nil : "The keyboard trigger tap was turned off by macOS. " + Self.permissionMessage
        lock.unlock()
    }

    /// Creates the tap on a new thread and waits briefly for the result, so a failure is reported at once.
    private func start() {
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [weak self] in
            guard let self else { ready.signal(); return }
            self.runTap(ready: ready)
        }
        thread.name = "molanzi.keyboard-triggers"
        thread.qualityOfService = .userInteractive
        lock.lock(); self.thread = thread; lock.unlock()
        thread.start()
        if ready.wait(timeout: .now() + 1) == .timedOut {
            lock.lock(); failure = "The keyboard trigger tap did not start in time."; lock.unlock()
        }
    }

    private func runTap(ready: DispatchSemaphore) {
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: mask, callback: { _, type, event, context in
                                               guard let context else { return Unmanaged.passUnretained(event) }
                                               let owner = Unmanaged<KeyboardTriggerTap>.fromOpaque(context).takeUnretainedValue()
                                               return owner.handle(type: type, event: event)
                                           }, userInfo: context),
              let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0),
              let loop = CFRunLoopGetCurrent() else {
            lock.lock()
            failure = Self.permissionMessage
            thread = nil
            lock.unlock()
            log.error("Could not create the keyboard trigger tap")
            ready.signal()
            return
        }
        CFRunLoopAddSource(loop, source, .commonModes)
        lock.lock()
        tap = port
        runLoop = loop
        failure = nil
        lock.unlock()
        log.info("Keyboard trigger tap started")
        ready.signal()
        CFRunLoopRun()
        CFRunLoopRemoveSource(loop, source, .commonModes)
        CFRunLoopSourceInvalidate(source)
        CFMachPortInvalidate(port)
        log.info("Keyboard trigger tap stopped")
    }

    /// Runs on the tap thread for every event; it must answer quickly and must not throw.
    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            lock.lock()
            let released = filter.reset()
            let port = tap
            lock.unlock()
            inbox.push(released)
            // A slow moment is not a reason to give up: switch back on, with every trigger released.
            // Otherwise the next arm tries again and reports the failure meanwhile.
            if type == .tapDisabledByTimeout, let port { CGEvent.tapEnable(tap: port, enable: true) }
            else { lock.lock(); failure = "macOS turned off the keyboard trigger tap."; lock.unlock() }
            return Unmanaged.passUnretained(event)
        }
        if event.getIntegerValueField(.eventSourceUserData) == MacKeyEmitter.ownEventMarker
            || event.getIntegerValueField(.eventSourceUnixProcessID) == ownProcess {
            return Unmanaged.passUnretained(event)
        }
        let input: KeyboardChordFilter.Input
        let keyCode = CGKeyCode(truncatingIfNeeded: event.getIntegerValueField(.keyboardEventKeycode))
        switch type {
        case .keyDown: input = .keyDown(keyCode: keyCode, autorepeat: event.getIntegerValueField(.keyboardEventAutorepeat) != 0)
        case .keyUp: input = .keyUp(keyCode: keyCode)
        case .flagsChanged: input = .flagsChanged(keyCode: keyCode, flags: event.flags)
        case .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel: input = .pointer
        default: return Unmanaged.passUnretained(event)
        }
        lock.lock()
        let output = filter.handle(input)
        lock.unlock()
        inbox.push(output.signals)
        return output.consume ? nil : Unmanaged.passUnretained(event)
    }
}
