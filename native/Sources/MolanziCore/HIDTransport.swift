import Foundation
import IOKit
import IOKit.hid

protocol DeviceTransport: AnyObject {
    var heartbeatEnabled: Bool { get set }
    var lastHeartbeat: Date? { get }
    var onKeyEvent: ((VendorKeyEvent) -> Void)? { get set }
    var onPump: (() -> Void)? { get set }
    func open() throws
    func close()
    func setSoftwareOnline(_ online: Bool) throws
    func pump(for duration: TimeInterval) throws
    func queryOnline() throws -> Bool
    func readBattery() throws -> DeviceBattery
    func readLighting() throws -> DeviceLighting
    var acknowledgedKnobBrightness: UInt8? { get }
    func writeLighting(_ desired: DeviceLighting, expected: DeviceLighting, setKnobBrightness: Bool) throws
    func readKey(index: Int) throws -> KeyBinding
    func writeKey(index: Int, code: UInt8) throws
    func takeKeyEvents() -> [VendorKeyEvent]
}

extension DeviceTransport {
    var acknowledgedKnobBrightness: UInt8? { nil }
    var onKeyEvent: ((VendorKeyEvent) -> Void)? { get { nil } set {} }
    var onPump: (() -> Void)? { get { nil } set {} }
    func takeKeyEvents() -> [VendorKeyEvent] { [] }
    func readLighting() throws -> DeviceLighting { throw DeviceProtocolError.message("This connection does not support reading lighting.") }
    func writeLighting(_ desired: DeviceLighting, expected: DeviceLighting, setKnobBrightness: Bool) throws { throw DeviceProtocolError.message("This connection does not support writing lighting.") }
    func readBattery() throws -> DeviceBattery { throw DeviceProtocolError.message("Battery readings are not supported by this connection.") }
}

/// The instance, callbacks and all IOKit operations are used only on the device worker thread.
final class MacHIDTransport: DeviceTransport {
    private(set) var acknowledgedKnobBrightness: UInt8?
    var heartbeatEnabled = false {
        didSet {
            if !heartbeatEnabled { lastHeartbeat = nil }
            if heartbeatEnabled != oldValue { nextHeartbeat = 0 }
        }
    }
    var onKeyEvent: ((VendorKeyEvent) -> Void)?
    var onPump: (() -> Void)?
    private var softwareOnline = false
    private var device: IOHIDDevice?
    private var runLoop: CFRunLoop?
    private var buffer: UnsafeMutablePointer<UInt8>?
    private var frames: [[UInt8]] = []
    private var keyEvents: [VendorKeyEvent] = []
    private var removed = false
    private var callbackError: String?
    private var nextHeartbeat: TimeInterval = 0
    private(set) var lastHeartbeat: Date?

    func open() throws {
        close()
        guard let matching = IOServiceMatching("IOHIDDevice") else {
            throw DeviceProtocolError.message("Could not enumerate HID devices.")
        }
        let dictionary = matching as NSMutableDictionary
        dictionary[kIOHIDVendorIDKey] = DeviceProtocol.vendorID
        dictionary[kIOHIDProductIDKey] = DeviceProtocol.productID
        var iterator: io_iterator_t = 0
        let result = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard result == KERN_SUCCESS else { throw ioError("HID enumeration failed", result) }
        defer { IOObjectRelease(iterator) }
        var candidates: [IOHIDDevice] = []
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            let candidate = IOHIDDeviceCreate(kCFAllocatorDefault, service)
            IOObjectRelease(service)
            guard let candidate = candidate else { continue }
            if (IOHIDDeviceGetProperty(candidate, kIOHIDPrimaryUsagePageKey as CFString) as? NSNumber)?.intValue
                == DeviceProtocol.vendorUsagePage {
                candidates.append(candidate)
            }
        }
        guard candidates.count == 1 else {
            throw DeviceProtocolError.message(candidates.isEmpty ? "Vibe Key was not found. Connect its USB receiver." : "Connect only one Vibe Key receiver.")
        }
        let selected = candidates[0]
        let opened = IOHIDDeviceOpen(selected, IOOptionBits(kIOHIDOptionsTypeNone))
        guard opened == kIOReturnSuccess else {
            let detail: String
            switch UInt32(bitPattern: opened) {
            case 0xE00002E2: detail = "Input Monitoring permission is missing. Allow Molanzi in System Settings and restart it"
            case 0xE00002C5: detail = "The device is in use. Quit Studio or other capture processes"
            default: detail = "Could not open the vendor channel"
            }
            throw ioError(detail, opened)
        }
        device = selected
        guard let currentRunLoop = CFRunLoopGetCurrent() else {
            close()
            throw DeviceProtocolError.message("Could not obtain the device worker's run loop.")
        }
        runLoop = currentRunLoop
        removed = false
        callbackError = nil
        frames.removeAll()
        keyEvents.removeAll()
        let bytes = UnsafeMutablePointer<UInt8>.allocate(capacity: 512)
        bytes.initialize(repeating: 0, count: 512)
        buffer = bytes
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(selected, bytes, 512, { context, result, _, _, reportID, report, length in
            guard let context = context else { return }
            let transport = Unmanaged<MacHIDTransport>.fromOpaque(context).takeUnretainedValue()
            if result != kIOReturnSuccess {
                transport.callbackError = String(format: "Could not read the HID report: 0x%08X", UInt32(bitPattern: result))
                return
            }
            guard length == 63 || length == 64 else { return }
            if let frame = DeviceProtocol.decodeReport(reportID: reportID,
                                                       bytes: Array(UnsafeBufferPointer(start: report, count: length))) {
                transport.receiveDecodedFrame(frame)
            }
        }, context)
        IOHIDDeviceRegisterRemovalCallback(selected, { context, _, _ in
            guard let context = context else { return }
            Unmanaged<MacHIDTransport>.fromOpaque(context).takeUnretainedValue().removed = true
        }, context)
        IOHIDDeviceScheduleWithRunLoop(selected, currentRunLoop, CFRunLoopMode.defaultMode.rawValue)
        nextHeartbeat = 0
    }

    func close() {
        acknowledgedKnobBrightness = nil
        softwareOnline = false
        heartbeatEnabled = false
        if let device = device {
            if let buffer = buffer { IOHIDDeviceRegisterInputReportCallback(device, buffer, 512, nil, nil) }
            IOHIDDeviceRegisterRemovalCallback(device, nil, nil)
            if let runLoop = runLoop { IOHIDDeviceUnscheduleFromRunLoop(device, runLoop, CFRunLoopMode.defaultMode.rawValue) }
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        device = nil
        runLoop = nil
        buffer?.deinitialize(count: 512)
        buffer?.deallocate()
        buffer = nil
        frames.removeAll()
        keyEvents.removeAll()
        callbackError = nil
        removed = false
        lastHeartbeat = nil
    }

    func pump(for duration: TimeInterval = 0.01) throws {
        if duration > 0 { CFRunLoopRunInMode(CFRunLoopMode.defaultMode, duration, false) }
        // Handle removal and callback errors first; never emit a stale due single tap after a known disconnect.
        if device != nil {
            if removed { throw DeviceProtocolError.message("The USB receiver disconnected. Waiting to reconnect.") }
            if let error = callbackError { throw DeviceProtocolError.message(error) }
        }
        // Keep advancing gesture timers while waiting for a query; callbacks must not re-enter device queries or writes.
        onPump?()
        // The heartbeat turns off standard HID direct output, so send it only once the host can take over input.
        guard device != nil, heartbeatEnabled, softwareOnline else { return }
        if ProcessInfo.processInfo.systemUptime >= nextHeartbeat {
            // The heartbeat has no confirmed ACK; a successful send does not mean the device itself is online.
            try send(DeviceProtocol.heartbeat)
            lastHeartbeat = Date()
            nextHeartbeat = ProcessInfo.processInfo.systemUptime + 1
        }
    }

    func setSoftwareOnline(_ online: Bool) throws {
        // Sent synchronously on the same worker with no separate heartbeat queue; leftover heartbeats must not go out after going offline.
        if !online { heartbeatEnabled = false; softwareOnline = false }
        try send(DeviceProtocol.softwareOnline(online))
        softwareOnline = online
    }

    func queryOnline() throws -> Bool {
        let frame = try exchange(DeviceProtocol.onlineRequest, timeout: 0.8, matching: DeviceProtocol.matchesOnlineReply)
        let online = try DeviceProtocol.parseOnline(frame)
        if !online { acknowledgedKnobBrightness = nil }
        return online
    }

    func readBattery() throws -> DeviceBattery {
        let frame = try exchange(DeviceProtocol.batteryRequest, timeout: 0.8,
                                 matching: DeviceProtocol.matchesBatteryReply)
        return try DeviceProtocol.parseBattery(frame)
    }

    func readLighting() throws -> DeviceLighting {
        try DeviceProtocol.parseLighting(exchange(DeviceProtocol.lightingRequest, matching: DeviceProtocol.matchesLightingReply))
    }

    func writeLighting(_ desired: DeviceLighting, expected: DeviceLighting, setKnobBrightness: Bool) throws {
        for request in try DeviceProtocol.lightingWrites(desired, expected: expected, setKnobBrightness: setKnobBrightness) {
            let knob = request[4] == 0x40 && request[5] == 3
            // After a timeout, an earlier value must not count as confirming this command.
            if knob { acknowledgedKnobBrightness = nil }
            _ = try exchange(request) { DeviceProtocol.matchesLightingWriteReply($0, request: request) }
            if knob { acknowledgedKnobBrightness = request[27] }
        }
    }

    func takeKeyEvents() -> [VendorKeyEvent] {
        defer { keyEvents.removeAll(keepingCapacity: true) }
        return keyEvents
    }

    func receiveDecodedFrame(_ frame: [UInt8]) {
        if let event = VendorKeyEvent.decode(frame) {
            // Queries pump this callback too; send keys right away so a query timeout does not squeeze the Fn down and up edges together.
            // The handler may only perform host input; it must not re-enter device queries or writes here.
            if let onKeyEvent { onKeyEvent(event) }
            else if keyEvents.count < 512 { keyEvents.append(event) }
            else { callbackError = "Device key events are backed up. Releasing keys and reconnecting." }
            return
        }
        frames.append(frame)
        if frames.count > 128 { frames.removeFirst(frames.count - 128) }
    }

    func readKey(index: Int) throws -> KeyBinding {
        let frame = try exchange(DeviceProtocol.readRequest(index: index)) {
            DeviceProtocol.matchesReply($0, access: 0x11, index: index)
        }
        return KeyBinding(index: index, entries: try DeviceProtocol.parseEntries(frame).map { KeyEntry(type: $0[0], code: $0[1]) })
    }

    func writeKey(index: Int, code: UInt8) throws {
        _ = try exchange(DeviceProtocol.writeRequest(index: index, entries: [[2, code]])) {
            DeviceProtocol.matchesReply($0, access: 0x14, index: index)
        }
    }

    private func exchange(_ request: [UInt8], timeout: TimeInterval = 1.3,
                          matching: ([UInt8]) -> Bool) throws -> [UInt8] {
        guard device != nil else { throw DeviceProtocolError.message("The device is not connected.") }
        try pump(for: 0.001)
        frames.removeAll()
        try send(request)
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while ProcessInfo.processInfo.systemUptime < deadline {
            try pump(for: 0.02)
            while !frames.isEmpty {
                let frame = frames.removeFirst()
                if matching(frame) { return frame }
            }
        }
        throw DeviceProtocolError.message("The device response timed out. Make sure Vibe Key is on and close other configuration tools.")
    }

    private func send(_ request: [UInt8]) throws {
        guard let device = device else { throw DeviceProtocolError.message("The device is not connected.") }
        let wire = try DeviceProtocol.encodeReport(request)
        let result = wire.withUnsafeBufferPointer {
            IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(DeviceProtocol.reportID), $0.baseAddress!, wire.count)
        }
        guard result == kIOReturnSuccess else { throw ioError("Could not send the device report", result) }
    }

    private func ioError(_ message: String, _ result: IOReturn) -> DeviceProtocolError {
        .message(String(format: "%@ (0x%08X).", message, UInt32(bitPattern: result)))
    }
}

/// The demo path only keeps memory state; it never builds an IOKit device or calls input permission APIs.
final class DemoHIDTransport: DeviceTransport {
    private(set) var acknowledgedKnobBrightness: UInt8?
    var heartbeatEnabled = false {
        didSet { if !heartbeatEnabled { lastHeartbeat = nil } }
    }
    private var keys = DeviceProtocol.defaultCodes.enumerated().map { KeyBinding(index: $0.offset, entries: [KeyEntry(code: $0.element)]) }
    private var lighting = DeviceLighting(mode: 2, brightness: 2, lights: (0..<4).map {
        IndicatorLight(type: $0 == 0 ? 2 : 1, workTime: 10, breatheLevel: 2, breatheBrightness: 2, alwaysOnBrightness: 2)
    })
    func readLighting() throws -> DeviceLighting {
        guard opened else { throw DeviceProtocolError.message("The demo device is not connected.") }
        return lighting
    }
    func writeLighting(_ desired: DeviceLighting, expected: DeviceLighting, setKnobBrightness: Bool) throws {
        _ = try DeviceProtocol.lightingWrites(desired, expected: expected, setKnobBrightness: setKnobBrightness)
        guard opened else { throw DeviceProtocolError.message("The demo device is not connected.") }
        if setKnobBrightness || desired.lights[3].alwaysOnBrightness != expected.lights[3].alwaysOnBrightness {
            acknowledgedKnobBrightness = desired.lights[3].alwaysOnBrightness
        }
        lighting = desired
    }
    private var opened = false
    private(set) var lastHeartbeat: Date?
    func open() throws { opened = true; heartbeatEnabled = false; lastHeartbeat = nil }
    func close() { acknowledgedKnobBrightness = nil; opened = false; heartbeatEnabled = false; lastHeartbeat = nil }
    func pump(for duration: TimeInterval) throws {
        if opened, heartbeatEnabled, Date().timeIntervalSince(lastHeartbeat ?? .distantPast) >= 1 { lastHeartbeat = Date() }
    }
    func setSoftwareOnline(_ online: Bool) throws {}
    func queryOnline() throws -> Bool { opened }
    func readBattery() throws -> DeviceBattery {
        guard opened else { throw DeviceProtocolError.message("The demo device is not connected.") }
        return DeviceBattery(millivolts: 3900, percentage: 80, isCharging: false)
    }
    func readKey(index: Int) throws -> KeyBinding {
        guard opened, (0..<6).contains(index) else { throw DeviceProtocolError.invalidControl }
        return keys[index]
    }
    func writeKey(index: Int, code: UInt8) throws {
        _ = try DeviceProtocol.writeRequest(index: index, entries: [[2, code]])
        guard opened else { throw DeviceProtocolError.message("The demo device is not connected.") }
        keys[index] = KeyBinding(index: index, entries: [KeyEntry(code: code)])
    }
}
