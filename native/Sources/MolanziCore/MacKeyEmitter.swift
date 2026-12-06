import CoreGraphics
import Foundation
import OSLog

public enum MacKeyEmitterError: LocalizedError, Equatable {
    case unsupportedType(UInt8)
    case unsupportedCode(UInt8)
    case tooManyEntries
    case sourceUnavailable
    case eventUnavailable(UInt8)

    public var errorDescription: String? {
        switch self {
        case .unsupportedType(let type):
            return String(format: "Device mapping type 0x%02X is not supported. Only keyboard type 0x02 is supported.", type)
        case .unsupportedCode(let code):
            return String(format: "Key code 0x%02X has no macOS virtual-key mapping (F21–F24 are not supported yet).", code)
        case .tooManyEntries: return "A control's key combination must not exceed 24 entries."
        case .sourceUnavailable: return "Could not create a macOS keyboard event source."
        case .eventUnavailable(let code): return String(format: "Could not create a macOS keyboard event for key code 0x%02X.", code)
        }
    }
}

/// Used by the device worker thread; the caller manages control holds, repeat reports and cross-control reference counts.
public final class MacKeyEmitter {
    /// Stamped into `eventSourceUserData` of every event this app posts, so its own keyboard tap lets them through.
    public static let ownEventMarker: Int64 = 0x4D4C5A49
    private static let logger = Logger(subsystem: "com.madappgang.molanzi", category: "emitter")
    private let hardwareFlags: () -> CGEventFlags
    private let physicalFn: (() throws -> Bool)?
    private let physicalModifiers: (() throws -> CGEventFlags)?
    private let sourceFactory: () -> CGEventSource?
    private let eventFactory: (CGEventSource, CGKeyCode, Bool) -> CGEvent?
    private let post: (CGEvent) throws -> Void
    private var source: CGEventSource?
    private var lastHardwareCaps: Bool?
    private var capsLock: Bool?

    public init() {
        hardwareFlags = { CGEventSource.flagsState(.hidSystemState) }
        let fnMonitor = PhysicalFnMonitor()
        physicalFn = nil
        physicalModifiers = { try fnMonitor.modifierFlags() }
        sourceFactory = { CGEventSource(stateID: .privateState) }
        eventFactory = { CGEvent(keyboardEventSource: $0, virtualKey: $1, keyDown: $2) }
        post = { $0.post(tap: .cghidEventTap) }
    }

    // Tests replace only event posting and hardware flags; they never send keys to the desktop or read other keyboards.
    init(hardwareFlags: @escaping () -> CGEventFlags,
         physicalFn: (() throws -> Bool)? = nil,
         physicalModifiers: (() throws -> CGEventFlags)? = nil,
         sourceFactory: @escaping () -> CGEventSource? = { CGEventSource(stateID: .privateState) },
         eventFactory: @escaping (CGEventSource, CGKeyCode, Bool) -> CGEvent? = {
             CGEvent(keyboardEventSource: $0, virtualKey: $1, keyDown: $2)
         }, post: @escaping (CGEvent) throws -> Void) {
        self.hardwareFlags = hardwareFlags
        self.physicalFn = physicalFn
        self.physicalModifiers = physicalModifiers
        self.sourceFactory = sourceFactory
        self.eventFactory = eventFactory
        self.post = post
    }

    /// Starts listening as soon as the bridge is ready, rather than waiting for an AU05 press to begin tracking real modifier keys.
    func prepareFnMonitoring() throws {
        if let physicalModifiers { _ = try physicalModifiers() }
        else if let physicalFn { _ = try physicalFn() }
    }

    /// heldModifiers must include controls still held besides this one; an up must not drop other controls' modifier keys either.
    /// suppressedPhysical names real modifier keys that belong to a held keyboard trigger; the output leaves them out,
    /// so ⌃⌥K mapped to ⌘C sends ⌘C rather than ⌃⌥⌘C.
    /// Validates all types, key codes and event allocations before committing, so an invalid tail cannot leave half a combination pressed.
    @discardableResult
    public func emit(entries: [KeyEntry], pressed: Bool, heldModifiers: CGEventFlags = [],
                     suppressedPhysical: CGEventFlags = []) throws -> Int {
        let codes = try Self.validatedCodes(entries)
        guard !codes.isEmpty else { return 0 }
        let modifiers = codes.filter { !Self.modifierFlags(forCode: $0).isEmpty }
        let keys = codes.filter { Self.modifierFlags(forCode: $0).isEmpty }
        let ordered = pressed ? modifiers + keys : Array((modifiers + keys).reversed())
        if source == nil { source = sourceFactory() }
        guard let source else { throw MacKeyEmitterError.sourceUnavailable }

        // The HID aggregate state also includes the Cmd/Shift/Option/Control/Fn and side bits this app synthesized.
        // Real modifier keys are rebuilt by a separate monitor; this app's holds come only from remaining/heldModifiers.
        var physical = hardwareFlags()
        if let physicalModifiers {
            let modifiers = try physicalModifiers()
            physical.subtract(PhysicalModifierState.managedMask)
            physical.formUnion(modifiers.intersection(PhysicalModifierState.managedMask))
        } else if let physicalFn {
            let pressed = try physicalFn()
            physical.remove(.maskSecondaryFn)
            if pressed { physical.insert(.maskSecondaryFn) }
        }
        if !suppressedPhysical.isEmpty { physical = Self.subtracting(suppressedPhysical, from: physical) }
        let hardwareCaps = physical.contains(.maskAlphaShift)
        if lastHardwareCaps == nil || lastHardwareCaps != hardwareCaps { capsLock = hardwareCaps }
        lastHardwareCaps = hardwareCaps
        var plannedCaps = capsLock ?? hardwareCaps
        var remaining = pressed ? [] : modifiers
        var events: [(event: CGEvent, caps: Bool)] = []
        for code in ordered {
            let modifier = Self.modifierFlags(forCode: code)
            if !modifier.isEmpty {
                if pressed { remaining.append(code) }
                else { remaining.removeAll { $0 == code } }
            }
            // Caps Lock is a lock: press toggles, release keeps it; it cannot be implemented as uppercase-while-held.
            if code == 0x39 && pressed { plannedCaps.toggle() }
            var flags = physical.union(heldModifiers).union(Self.flags(forCodes: remaining))
            if plannedCaps { flags.insert(.maskAlphaShift) }
            else { flags.remove(.maskAlphaShift) }
            guard let virtualKey = Self.virtualKey(for: code),
                  let event = eventFactory(source, virtualKey, pressed) else {
                throw MacKeyEmitterError.eventUnavailable(code)
            }
            // F1–F20 down and up carry their own function category bit, regardless of whether the physical Fn is held.
            // Classify by virtual key so aliases mapped to F13–F15, such as Print Screen, behave the same;
            // do not add to modifiers/remaining, so function keys never become a held Fn.
            if Self.functionVirtualKeys.contains(virtualKey) { flags.insert(.maskSecondaryFn) }
            event.type = (!modifier.isEmpty || code == 0x39) ? .flagsChanged : pressed ? .keyDown : .keyUp
            event.flags = flags
            event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
            event.setIntegerValueField(.eventSourceUserData, value: Self.ownEventMarker)
            events.append((event, plannedCaps))
        }
        for item in events {
            try post(item.event)
            capsLock = item.caps
            // Logs only event metadata this app generates for AU05, never key content from other keyboards.
            Self.logger.debug("type=\(item.event.type.rawValue, privacy: .public) keycode=\(item.event.getIntegerValueField(.keyboardEventKeycode), privacy: .public) flags=\(item.event.flags.rawValue, privacy: .public)")
        }
        return events.count
    }

    public static func validate(entries: [KeyEntry]) throws { _ = try validatedCodes(entries) }

    /// Removes modifier keys from a flag set. A family bit such as Command stays while the key on the other side is still held.
    static func subtracting(_ suppressed: CGEventFlags, from flags: CGEventFlags) -> CGEventFlags {
        var result = flags
        let suppressedSides = suppressed.intersection(sideMask)
        result.subtract(suppressedSides)
        for key in ModifierKey.allCases where suppressed.contains(key.familyFlag) || suppressedSides.contains(key.sideFlag) {
            let twins = ModifierKey.allCases.filter { $0.familyFlag == key.familyFlag }
            if !twins.contains(where: { result.contains($0.sideFlag) }) { result.remove(key.familyFlag) }
        }
        return result
    }

    private static let sideMask = ModifierKey.allCases.reduce(into: CGEventFlags()) { $0.formUnion($1.sideFlag) }

    private static let functionVirtualKeys: Set<CGKeyCode> = [
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111,
        105, 107, 113, 106, 64, 79, 80, 90
    ]

    /// Caps Lock is not a held modifier key; its lock state is kept by the system flags and the emitter together.
    public static func modifierFlags(for entries: [KeyEntry]) -> CGEventFlags {
        flags(forCodes: entries.filter { $0.type == 2 }.map(\.code))
    }

    private static func flags(forCodes codes: [UInt8]) -> CGEventFlags {
        codes.reduce(into: CGEventFlags()) { $0.formUnion(modifierFlags(forCode: $1)) }
    }

    private static func modifierFlags(forCode code: UInt8) -> CGEventFlags {
        // Low bits use the side markers from IOLLEvent.h, preserving left/right modifier keys and combination semantics.
        switch code {
        case 1: return .maskSecondaryFn
        case 0xE0: return [.maskControl, CGEventFlags(rawValue: 0x0001)]
        case 0xE1: return [.maskShift, CGEventFlags(rawValue: 0x0002)]
        case 0xE2: return [.maskAlternate, CGEventFlags(rawValue: 0x0020)]
        case 0xE3: return [.maskCommand, CGEventFlags(rawValue: 0x0008)]
        case 0xE4: return [.maskControl, CGEventFlags(rawValue: 0x2000)]
        case 0xE5: return [.maskShift, CGEventFlags(rawValue: 0x0004)]
        case 0xE6: return [.maskAlternate, CGEventFlags(rawValue: 0x0040)]
        case 0xE7: return [.maskCommand, CGEventFlags(rawValue: 0x0010)]
        default: return []
        }
    }

    private static func validatedCodes(_ entries: [KeyEntry]) throws -> [UInt8] {
        guard entries.count <= 24 else { throw MacKeyEmitterError.tooManyEntries }
        var seen = Set<UInt8>()
        var codes: [UInt8] = []
        for entry in entries {
            guard entry.type == 2 else { throw MacKeyEmitterError.unsupportedType(entry.type) }
            if entry.code == 0 { continue }
            guard virtualKey(for: entry.code) != nil else { throw MacKeyEmitterError.unsupportedCode(entry.code) }
            if seen.insert(entry.code).inserted { codes.append(entry.code) }
        }
        return codes
    }

    /// HID usage → macOS virtual key; follows Apple's USB2ADB mapping and explicitly rejects the undefined F21–F24.
    public static func virtualKey(for code: UInt8) -> CGKeyCode? {
        switch code {
        case 1: return 0x3F
        case 0x04...0x1D:
            let letters: [CGKeyCode] = [0x00,0x0B,0x08,0x02,0x0E,0x03,0x05,0x04,0x22,0x26,0x28,0x25,0x2E,
                                       0x2D,0x1F,0x23,0x0C,0x0F,0x01,0x11,0x20,0x09,0x0D,0x07,0x10,0x06]
            return letters[Int(code - 0x04)]
        case 0x1E...0x27: return [0x12,0x13,0x14,0x15,0x17,0x16,0x1A,0x1C,0x19,0x1D][Int(code - 0x1E)]
        case 0x28...0x39:
            return [0x24,0x35,0x33,0x30,0x31,0x1B,0x18,0x21,0x1E,0x2A,0x2A,0x29,0x27,0x32,0x2B,0x2F,0x2C,0x39][Int(code - 0x28)]
        case 0x3A...0x45: return [0x7A,0x78,0x63,0x76,0x60,0x61,0x62,0x64,0x65,0x6D,0x67,0x6F][Int(code - 0x3A)]
        case 0x46...0x52: return [0x69,0x6B,0x71,0x72,0x73,0x74,0x75,0x77,0x79,0x7C,0x7B,0x7D,0x7E][Int(code - 0x46)]
        case 0x53...0x63: return [0x47,0x4B,0x43,0x4E,0x45,0x4C,0x53,0x54,0x55,0x56,0x57,0x58,0x59,0x5B,0x5C,0x52,0x41][Int(code - 0x53)]
        case 0x64: return 0x0A
        case 0x65: return 0x6E
        case 0x68...0x6F: return [0x69,0x6B,0x71,0x6A,0x40,0x4F,0x50,0x5A][Int(code - 0x68)]
        case 0xE0...0xE7: return [0x3B,0x38,0x3A,0x37,0x3E,0x3C,0x3D,0x36][Int(code - 0xE0)]
        default: return nil
        }
    }
}
