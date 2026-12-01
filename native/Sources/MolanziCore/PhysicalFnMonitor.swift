import CoreGraphics
import Foundation
import OSLog

/// Updates state only from the side key that changed in a real event; never inherits feedback from synthesized modifier keys via other bits.
struct PhysicalModifierState {
    private var held = Set<Int64>()
    var pressed: Bool { held.contains(63) }
    var flags: CGEventFlags {
        held.reduce(into: CGEventFlags()) { result, key in
            if key == 63 { result.insert(.maskSecondaryFn) }
            else if let modifier = Self.modifiers[key] { result.formUnion(modifier.family); result.formUnion(modifier.side) }
        }
    }

    private static let modifiers: [Int64: (family: CGEventFlags, side: CGEventFlags)] = [
        59: (.maskControl, CGEventFlags(rawValue: 0x0001)),
        62: (.maskControl, CGEventFlags(rawValue: 0x2000)),
        56: (.maskShift, CGEventFlags(rawValue: 0x0002)),
        60: (.maskShift, CGEventFlags(rawValue: 0x0004)),
        58: (.maskAlternate, CGEventFlags(rawValue: 0x0020)),
        61: (.maskAlternate, CGEventFlags(rawValue: 0x0040)),
        55: (.maskCommand, CGEventFlags(rawValue: 0x0008)),
        54: (.maskCommand, CGEventFlags(rawValue: 0x0010))
    ]
    static let managedMask: CGEventFlags = modifiers.values.reduce(into: CGEventFlags.maskSecondaryFn) {
        $0.formUnion($1.family); $0.formUnion($1.side)
    }
    static func isModifier(_ keyCode: Int64) -> Bool { keyCode == 63 || modifiers[keyCode] != nil }

    init(pressed: Bool = false) { if pressed { held.insert(63) } }

    mutating func resetAfterInterruption() { held.removeAll() }

    /// On deactivation, clear a cache that may have missed a release, so a stale true cannot taint later actions.
    @discardableResult
    mutating func receive(type: CGEventType, sourcePID: Int64,
                          keyCode: Int64, flags: CGEventFlags) -> Bool {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            resetAfterInterruption()
            return true
        }
        guard type == .flagsChanged, sourcePID == 0, Self.isModifier(keyCode) else { return false }
        let mask = keyCode == 63 ? CGEventFlags.maskSecondaryFn : Self.modifiers[keyCode]!.side
        if flags.contains(mask) { held.insert(keyCode) }
        else { held.remove(keyCode) }
        return false
    }
}

// Compatibility with the old Fn-only state tests; production logic now tracks all real modifier keys.
typealias PhysicalFnState = PhysicalModifierState

private struct PhysicalFnMonitorError: LocalizedError {
    let detail: String
    var errorDescription: String? { "Could not monitor physical Fn state: " + detail }
}

/// Used only by the device worker thread; the first read must come before this app's first synthesized event.
final class PhysicalFnMonitor {
    private let log = Logger(subsystem: "com.madappgang.molanzi", category: "physical-fn")
    private var state = PhysicalModifierState()
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var runLoop: CFRunLoop?

    deinit {
        if let source, let runLoop {
            CFRunLoopRemoveSource(runLoop, source, .commonModes)
        }
        if let source { CFRunLoopSourceInvalidate(source) }
        if let tap { CFMachPortInvalidate(tap) }
    }

    func isPressed() throws -> Bool {
        try modifierFlags().contains(.maskSecondaryFn)
    }

    func modifierFlags() throws -> CGEventFlags {
        if tap == nil { try start() }
        guard let tap, CFMachPortIsValid(tap) else {
            throw PhysicalFnMonitorError(detail: "The monitoring port is no longer valid.")
        }
        if !CGEvent.tapIsEnabled(tap: tap) {
            state.resetAfterInterruption()
            log.warning("Modifier key monitor was interrupted; cleared the cache and re-enabled it.")
            CGEvent.tapEnable(tap: tap, enable: true)
        }
        guard CGEvent.tapIsEnabled(tap: tap) else {
            throw PhysicalFnMonitorError(detail: "Monitoring is paused. Check Input Monitoring permission.")
        }
        return state.flags
    }

    private func start() throws {
        let mask = CGEventMask(1) << CGEventType.flagsChanged.rawValue
        guard let newTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                let monitor = Unmanaged<PhysicalFnMonitor>.fromOpaque(context).takeUnretainedValue()
                monitor.receive(type: type, event: event)
                return Unmanaged.passUnretained(event)
            }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            throw PhysicalFnMonitorError(detail: "Could not create the modifier monitor. Check Input Monitoring permission.")
        }
        guard CFMachPortIsValid(newTap), CGEvent.tapIsEnabled(tap: newTap),
              let newSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0),
              let currentLoop = CFRunLoopGetCurrent() else {
            CFMachPortInvalidate(newTap)
            throw PhysicalFnMonitorError(detail: "Could not start the modifier monitor.")
        }
        // Synthesized modifier keys left by an old process can also taint the initial state; trust only real side-key changes seen by this monitor.
        tap = newTap
        source = newSource
        runLoop = currentLoop
        CFRunLoopAddSource(currentLoop, newSource, .commonModes)
    }

    private func receive(type: CGEventType, event: CGEvent) {
        let sourcePID = event.getIntegerValueField(.eventSourceUnixProcessID)
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        // Diagnoses only the source and state of modifier keys, never normal key content.
        if type == .flagsChanged, keyCode == 63 {
            log.debug("Fn source PID=\(sourcePID, privacy: .public), held=\(event.flags.contains(.maskSecondaryFn))")
        } else if type == .flagsChanged, PhysicalModifierState.isModifier(keyCode) {
            log.debug("Modifier key source PID=\(sourcePID, privacy: .public), key code=\(keyCode, privacy: .public), flags=\(event.flags.rawValue, privacy: .public)")
        }
        let shouldEnable = state.receive(
            type: type, sourcePID: sourcePID, keyCode: keyCode, flags: event.flags)
        if shouldEnable, let tap {
            log.warning("Modifier key monitor was interrupted; cleared the cache and re-enabled it.")
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }
}
