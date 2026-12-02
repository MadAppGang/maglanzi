import ApplicationServices
import CoreGraphics
import Foundation
import IOKit
import IOKit.hid
import IOKit.hidsystem
import OSLog

public enum InputPermission: Equatable, Sendable {
    case inputMonitoring, accessibility

    public var title: String { self == .inputMonitoring ? "Input Monitoring" : "Accessibility" }
    public var settingsURL: URL {
        let pane = self == .inputMonitoring ? "Privacy_ListenEvent" : "Privacy_Accessibility"
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
    }

    /// Checks current capability without opening the device or capturing keys; UI polling and the worker thread use the same test.
    public static func currentStatus() -> FnStatus {
        let access = NativeFnBackend().permissions()
        return FnStatus(inputPermission: access.input, accessibilityPermission: access.accessibility)
    }

    @MainActor public func requestAccess() {
        // Requested from the foreground button's call stack, before opening System Settings, without going through the device task queue.
        switch self {
        case .inputMonitoring:
            let hidGranted = IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
            // On some systems the HID request is denied outright; the event-tap request offers the system prompt for the same permission.
            let listenGranted = hidGranted || CGRequestListenEventAccess()
            Logger(subsystem: "com.madappgang.molanzi", category: "permissions")
                .info("Input Monitoring request: HID=\(hidGranted), event tap=\(listenGranted)")
        case .accessibility:
            if !AXIsProcessTrusted() {
                let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(options)
            } else if !CGPreflightPostEventAccess() {
                _ = CGRequestPostEventAccess()
            }
        }
    }
}

/// Fn is a local runtime bridge; only the device worker thread touches its state.
public struct FnStatus: Equatable, Sendable {
    public var enabled: Bool
    public var active: Bool
    public var pressed: Bool
    public var inputPermission: Bool?
    public var accessibilityPermission: Bool?
    public var error: String?
    public var events: Int
    /// Layers held on the device, lowest first; the highest one wins.
    public var activeLayers: [Int] = []
    /// Keyboard triggers are being watched and their gestures run.
    public var keyboardActive = false
    /// Why keyboard triggers cannot work, such as missing permission or a disabled event tap.
    public var keyboardError: String?

    public var missingPermissions: [InputPermission] {
        var missing: [InputPermission] = []
        if inputPermission != true { missing.append(.inputMonitoring) }
        if accessibilityPermission != true { missing.append(.accessibility) }
        return missing
    }

    public init(enabled: Bool = false, active: Bool = false, pressed: Bool = false,
                inputPermission: Bool? = nil, accessibilityPermission: Bool? = nil,
                error: String? = nil, events: Int = 0) {
        self.enabled = enabled
        self.active = active
        self.pressed = pressed
        self.inputPermission = inputPermission
        self.accessibilityPermission = accessibilityPermission
        self.error = error
        self.events = events
    }
}

public enum FnReport {
    /// AU05 uses one 0x01 slot as a custom key; six 0x01 values are the standard rollover error.
    public static func decode(reportID: Int, data: [UInt8]) -> Bool? {
        guard reportID == 3 else { return nil }
        let payload: ArraySlice<UInt8>
        if data.count == 9 {
            guard data[0] == 3 else { return nil }
            payload = data.dropFirst()
        } else {
            payload = data[...]
        }
        guard payload.count == 8, payload[payload.startIndex + 1] == 0 else { return nil }
        let codes = payload.dropFirst(2)
        return codes.filter { $0 == 1 }.count == 1 && !codes.contains(2) && !codes.contains(3)
    }

    /// Releasing the synthesized Fn keeps the real Fn and current hardware modifier keys.
    public static func flags(hardware: CGEventFlags, pressed: Bool) -> CGEventFlags {
        pressed ? hardware.union(.maskSecondaryFn) : hardware
    }
}

// The native interface can be swapped for a test double, so regression tests never touch input devices or send keys to the desktop.
protocol FnBackend: AnyObject {
    var callbackError: String? { get set }
    func permissions() -> (input: Bool?, accessibility: Bool)
    func requestPermissions()
    func open(onReport: @escaping (Int, [UInt8]) -> Void,
              onLost: @escaping (String) -> Void) throws
    func postFn(pressed: Bool) throws
    func close() throws
}

private struct FnFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// The standard input interface opens separately from the vendor interface; a failure does not close the vendor channel or stop the heartbeat.
final class NativeFnBackend: FnBackend {
    private let inputLog = Logger(subsystem: "com.madappgang.molanzi", category: "device-input")
    var callbackError: String?
    private var device: IOHIDDevice?
    private var source: CGEventSource?
    private let physicalFn = PhysicalFnMonitor()
    private var runLoop: CFRunLoop?
    private var buffer: UnsafeMutablePointer<UInt8>?
    private var onReport: ((Int, [UInt8]) -> Void)?
    private var onLost: ((String) -> Void)?
    private var scheduled = false
    private static let bufferSize = 64
    private static let permissionLog = Logger(subsystem: "com.madappgang.molanzi", category: "permissions")
    private static let permissionLogLock = NSLock()
    private static var previousPermissionDiagnostic: String?
    private let checkInput: () -> IOHIDAccessType
    private let checkListening: () -> Bool
    private let checkPosting: () -> Bool
    private let checkAccessibility: () -> Bool
    private let probeListening: () -> Bool

    init(checkInput: @escaping () -> IOHIDAccessType = { IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) },
         checkListening: @escaping () -> Bool = { CGPreflightListenEventAccess() },
         checkPosting: @escaping () -> Bool = { CGPreflightPostEventAccess() },
         checkAccessibility: @escaping () -> Bool = { AXIsProcessTrusted() },
         probeListening: @escaping () -> Bool = { NativeFnBackend.canListenToKeyboard() }) {
        self.checkInput = checkInput
        self.checkListening = checkListening
        self.checkPosting = checkPosting
        self.checkAccessibility = checkAccessibility
        self.probeListening = probeListening
    }

    deinit { try? close() }

    /// The preflight may still report denial while this process can already listen; verify that capability directly.
    /// Requests only keyboard events, so a successful mouse tap cannot hide missing keyboard permission.
    private static func canListenToKeyboard() -> Bool {
        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue)
            | (CGEventMask(1) << CGEventType.keyUp.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                         options: .listenOnly, eventsOfInterest: mask,
                                         callback: { _, _, event, _ in Unmanaged.passUnretained(event) },
                                         userInfo: nil) else { return false }
        // Not added to a run loop, so the callback never runs; the probe is invalidated and released on leaving this scope.
        defer { CFMachPortInvalidate(tap) }
        return CFMachPortIsValid(tap) && CGEvent.tapIsEnabled(tap: tap)
    }

    func permissions() -> (input: Bool?, accessibility: Bool) {
        let hid = checkInput()
        let listening = checkListening()
        let probe = listening ? nil : probeListening()
        let input = listening || probe == true
        // Read AX independently, as Digger does; no event preflight may block refreshing the other permission.
        let posting = checkPosting()
        let accessibility = checkAccessibility()
        // Logs only this process's permission result, never keyboard content; UI and worker log only when the state changes.
        let diagnostic = "HID=\(hid.rawValue), CGListen=\(listening), ListenProbe=\(probe.map(String.init) ?? "skipped"), CGPost=\(posting), AX=\(accessibility)"
        Self.permissionLogLock.lock()
        let changed = Self.previousPermissionDiagnostic != diagnostic
        Self.previousPermissionDiagnostic = diagnostic
        Self.permissionLogLock.unlock()
        if changed { Self.permissionLog.debug("Permission preflight: \(diagnostic, privacy: .public)") }
        return (input, accessibility)
    }

    func requestPermissions() {
        let access = permissions()
        let status = FnStatus(inputPermission: access.input, accessibilityPermission: access.accessibility)
        guard let permission = status.missingPermissions.first else { return }
        // Request only the one missing permission at a time. The system prompt goes to the main thread so it cannot block the device heartbeat.
        DispatchQueue.main.async {
            permission.requestAccess()
        }
    }

    static func matches(vendor: Int, product: Int, usagePage: Int, usage: Int) -> Bool {
        // Interface 2 starts with a Consumer collection; the same interface also carries keyboard Report ID 3.
        vendor == 0xFFF1 && product == 0x00DD &&
            ((usagePage == 12 && usage == 1) || (usagePage == 1 && usage == 6))
    }

    private func candidates() throws -> [IOHIDDevice] {
        let matching: CFDictionary = [
            "IOProviderClass": "IOHIDDevice", kIOHIDVendorIDKey: 0xFFF1,
            kIOHIDProductIDKey: 0x00DD
        ] as CFDictionary
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard result == KERN_SUCCESS else {
            throw FnFailure(message: "Could not enumerate the Fn input interface: \(Self.hex(result))")
        }
        defer { IOObjectRelease(iterator) }
        var devices: [IOHIDDevice] = []
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }
            guard let candidate = IOHIDDeviceCreate(kCFAllocatorDefault, service) else { continue }
            func number(_ key: String) -> Int {
                (IOHIDDeviceGetProperty(candidate, key as CFString) as? NSNumber)?.intValue ?? -1
            }
            if Self.matches(vendor: number(kIOHIDVendorIDKey), product: number(kIOHIDProductIDKey),
                            usagePage: number(kIOHIDPrimaryUsagePageKey), usage: number(kIOHIDPrimaryUsageKey)) {
                devices.append(candidate)
            }
        }
        return devices
    }

    func open(onReport: @escaping (Int, [UInt8]) -> Void,
              onLost: @escaping (String) -> Void) throws {
        let devices = try candidates()
        guard devices.count == 1, let device = devices.first else {
            throw FnFailure(message: "Fn bridging requires exactly one Vibe Key standard input interface.")
        }
        let result = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard result == kIOReturnSuccess else {
            let detail: String
            switch UInt32(bitPattern: result) {
            case 0xE00002E2: detail = "Allow Molanzi under Input Monitoring in System Settings, then reopen the app"
            case 0xE00002C5: detail = "The input interface is in use. Quit Studio or other capture tools"
            default: detail = "Could not open the Fn input interface"
            }
            throw FnFailure(message: "\(detail) (\(Self.hex(result))).")
        }
        self.device = device
        self.onReport = onReport
        self.onLost = onLost
        callbackError = nil
        do {
            _ = try physicalFn.isPressed()
            // The private source keeps its own event state; postFn chooses the posting tap separately.
            guard let source = CGEventSource(stateID: .privateState) else {
                throw FnFailure(message: "Could not create the Mac Fn event source.")
            }
            self.source = source
            guard let runLoop = CFRunLoopGetCurrent() else {
                throw FnFailure(message: "Could not obtain the Fn worker's run loop.")
            }
            self.runLoop = runLoop
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.bufferSize)
            buffer.initialize(repeating: 0, count: Self.bufferSize)
            self.buffer = buffer
            let context = Unmanaged.passUnretained(self).toOpaque()
            IOHIDDeviceRegisterInputReportCallback(device, buffer, Self.bufferSize, { context, result, sender, type, reportID, report, count in
                guard let context else { return }
                let owner = Unmanaged<NativeFnBackend>.fromOpaque(context).takeUnretainedValue()
                owner.receive(result: result, sender: sender, type: type,
                              reportID: reportID, report: report, count: count)
            }, context)
            IOHIDDeviceRegisterRemovalCallback(device, { context, _, sender in
                guard let context else { return }
                let owner = Unmanaged<NativeFnBackend>.fromOpaque(context).takeUnretainedValue()
                guard let current = owner.device,
                      sender == Unmanaged.passUnretained(current).toOpaque() else { return }
                owner.lost("The Vibe Key input interface disconnected.")
            }, context)
            IOHIDDeviceScheduleWithRunLoop(device, runLoop, CFRunLoopMode.defaultMode.rawValue)
            scheduled = true
            inputLog.info("AU05 standard input interface connected, waiting for device reports")
        } catch {
            try? close()
            throw error
        }
    }

    private func receive(result: IOReturn, sender: UnsafeMutableRawPointer?, type: IOHIDReportType,
                         reportID: UInt32, report: UnsafeMutablePointer<UInt8>, count: CFIndex) {
        let senderMatches = device.map { sender == Unmanaged.passUnretained($0).toOpaque() } ?? false
        inputLog.info("AU05 input callback: result=\(result), sender match=\(senderMatches), type=\(type.rawValue), report=\(reportID), length=\(count)")
        guard let device, sender == Unmanaged.passUnretained(device).toOpaque(), type == kIOHIDReportTypeInput else { return }
        guard result == kIOReturnSuccess else {
            lost("Could not read Fn input: \(Self.hex(result))")
            return
        }
        guard reportID == 3, count == 8 || count == 9 else { return }
        let bytes = Array(UnsafeBufferPointer(start: report, count: count))
        let fn = FnReport.decode(reportID: Int(reportID), data: bytes)
        // Logs only the target device's report shape and Fn state, never other keyboards or input content.
        inputLog.info("AU05 keyboard report: length=\(count), Fn=\(String(describing: fn), privacy: .public)")
        onReport?(Int(reportID), bytes)
    }

    private func lost(_ message: String) {
        callbackError = message
        onLost?(message)
    }

    func postFn(pressed: Bool) throws {
        guard let source else { throw FnFailure(message: "The Mac Fn event source is not ready.") }
        var hardware = CGEventSource.flagsState(.hidSystemState)
        hardware.remove(.maskSecondaryFn)
        if try physicalFn.isPressed() { hardware.insert(.maskSecondaryFn) }
        let flags = FnReport.flags(hardware: hardware, pressed: pressed)
        guard let event = CGEvent(keyboardEventSource: source, virtualKey: 63, keyDown: pressed) else {
            throw FnFailure(message: "Could not create the Mac Fn event.")
        }
        // Fn down and up are both flagsChanged; a normal key event cannot replace them.
        event.type = .flagsChanged
        event.flags = flags
        event.setIntegerValueField(.eventSourceUserData, value: MacKeyEmitter.ownEventMarker)
        // Input methods such as Doubao listen at the HID level; posting at the later session level would bypass those listeners.
        event.post(tap: .cghidEventTap)
        inputLog.info("Fn event posted: pressed=\(pressed), flags=\(flags.rawValue)")
    }

    func close() throws {
        var closeResult: IOReturn = kIOReturnSuccess
        if let device {
            if let buffer {
                IOHIDDeviceRegisterInputReportCallback(device, buffer, Self.bufferSize, nil, nil)
            }
            IOHIDDeviceRegisterRemovalCallback(device, nil, nil)
            if scheduled, let runLoop {
                IOHIDDeviceUnscheduleFromRunLoop(device, runLoop, CFRunLoopMode.defaultMode.rawValue)
            }
            closeResult = IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        // Release the context reference and input buffer only after the callback is cancelled and the run loop source removed.
        device = nil
        source = nil
        runLoop = nil
        scheduled = false
        onReport = nil
        onLost = nil
        buffer?.deinitialize(count: Self.bufferSize)
        buffer?.deallocate()
        buffer = nil
        if closeResult != kIOReturnSuccess {
            throw FnFailure(message: "Could not close the Fn input interface: \(Self.hex(closeResult))")
        }
    }

    private static func hex(_ result: IOReturn) -> String {
        String(format: "0x%08X", UInt32(bitPattern: result))
    }
}

public final class MacFnBridge {
    public private(set) var status = FnStatus()
    private let demo: Bool
    private let now: () -> TimeInterval
    private var backend: (any FnBackend)?
    private var connected = false
    private var online: Bool?
    private var opened = false
    private var fault: String?
    private var nextRetry: TimeInterval = 0

    public init(demo: Bool = false) {
        self.demo = demo
        self.now = { ProcessInfo.processInfo.systemUptime }
    }

    init(demo: Bool = false, backend: any FnBackend,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.demo = demo
        self.backend = backend
        self.now = now
    }

    deinit { close() }

    public func synchronize(enabled: Bool, connected: Bool, online: Bool?) {
        let wasReady = status.enabled && self.connected && self.online == true
        status.enabled = enabled
        self.connected = connected
        self.online = online
        if !enabled || !connected || online != true {
            stop()
            if !enabled && !status.pressed {
                fault = nil
                status.error = nil
            }
        } else if !wasReady {
            nextRetry = 0
        }
        pump()
    }

    public func refreshPermissions() {
        guard !demo else { return }
        let granted = updatePermissions()
        if granted && (!connected || online != true) && !status.pressed { status.error = nil }
        nextRetry = 0
        pump()
    }

    public func requestPermissions() {
        guard !demo else { return }
        let backend = getBackend()
        backend.requestPermissions()
        _ = updatePermissions()
        nextRetry = 0
        pump()
    }

    public func pump() {
        if opened, let message = backend?.callbackError {
            fault = message
            backend?.callbackError = nil
        }
        if let message = fault {
            fault = nil
            stop()
            status.error = message
            nextRetry = now() + 2
        }
        guard status.enabled, connected, online == true else { stop(); return }
        if status.pressed && !status.active {
            stop()
            guard !status.pressed else { return }
        }
        // The demo never creates an event source, touches hardware or reports the real bridge as active.
        guard !demo else { status.active = false; return }
        guard now() >= nextRetry else { return }
        nextRetry = now() + 2
        do {
            guard updatePermissions() else {
                stop()
                let missing = status.missingPermissions.map(\.title).joined(separator: " and ")
                status.error = "Molanzi needs \(missing) permission. Allow Molanzi in System Settings; it checks again automatically once granted."
                return
            }
            if !opened {
                try getBackend().open(onReport: { [weak self] reportID, data in
                    self?.receive(reportID: reportID, data: data)
                }, onLost: { [weak self] message in self?.lost(message) })
                opened = true
            }
            status.active = true
            status.error = nil
        } catch {
            stop()
            status.error = "The Mac Fn bridge is unavailable: \(error.localizedDescription)"
        }
    }

    public func close() {
        connected = false
        online = nil
        // Once the worker exits there are no more pumps, so give transient event allocation failures one bounded final retry.
        for _ in 0..<3 {
            stop()
            if !status.pressed { break }
        }
        if status.pressed, let error = status.error {
            fputs("Molanzi: \(error)\n", stderr)
        }
    }

    private func getBackend() -> any FnBackend {
        if let backend { return backend }
        let backend = NativeFnBackend()
        self.backend = backend
        return backend
    }

    private func updatePermissions() -> Bool {
        let permissions = getBackend().permissions()
        status.inputPermission = permissions.input
        status.accessibilityPermission = permissions.accessibility
        return permissions.input == true && permissions.accessibility
    }

    private func receive(reportID: Int, data: [UInt8]) {
        guard status.active, let pressed = FnReport.decode(reportID: reportID, data: data),
              pressed != status.pressed else { return }
        if pressed {
            // Keep a possibly committed press first; a failed send must still try the matching release.
            status.pressed = true
            do {
                guard let backend else { throw FnFailure(message: "The Fn event source is missing.") }
                try backend.postFn(pressed: true)
                status.events += 1
            } catch {
                lost("Could not process the Fn report: \(error.localizedDescription)")
            }
        } else {
            release()
        }
    }

    private func lost(_ message: String) {
        status.active = false
        status.error = message
        fault = message
        release()
    }

    private func release() {
        guard status.pressed else { return }
        do {
            guard let backend else { throw FnFailure(message: "The Fn event source is missing.") }
            try backend.postFn(pressed: false)
            status.pressed = false
            status.events += 1
        } catch {
            status.active = false
            status.error = "Could not send the Fn release event: \(error.localizedDescription)"
            fault = status.error
        }
    }

    private func stop() {
        status.active = false
        release()
        // On release failure keep the event source for the next pump to retry, rather than pretending the key was released.
        guard !status.pressed, opened else { return }
        do { try backend?.close() }
        catch { status.error = error.localizedDescription }
        opened = false
    }
}
