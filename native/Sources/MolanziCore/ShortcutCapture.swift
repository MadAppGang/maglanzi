import CoreGraphics
import Foundation

public enum ShortcutCaptureError: LocalizedError, Equatable {
    case modifierOnly
    case capsLockUnsupported
    case unsupportedKey(UInt16)

    public var errorDescription: String? {
        switch self {
        case .modifierOnly:
            return "Press a regular key as well. Select Fn or a standalone modifier from the keyboard list."
        case .unsupportedKey:
            return "Recording this key is not supported yet. Select it from the keyboard list."
        case .capsLockUnsupported:
            return "Caps Lock recording is not supported yet. Choose another key."
        }
    }
}

/// One overlapping hold span forms one combination; it is sealed once everything is released, so later typing does not chain into a macro.
public struct ShortcutRecordingSession {
    public private(set) var isComplete = false
    /// Exposes only keys seen in this recording and not yet released, so the caller can recover missed release events.
    /// Fn needs an explicit keyCode 63 event first; it cannot be inferred from a normal key's function flag.
    public var heldKeyCodes: Set<UInt16> {
        fnHeld ? heldKeys.union([63]) : heldKeys
    }
    public var candidate: [KeyEntry] {
        Self.modifierOrder.filter { recordedModifiers.contains($0) }.map { KeyEntry(code: $0) }
            + primaryOrder.map { KeyEntry(code: $0) }
    }

    private static let modifierOrder: [UInt8] = [0xE0, 0xE2, 0xE1, 0xE3, 1]
    private var recordedModifiers = Set<UInt8>()
    private var heldModifiers = Set<UInt8>()
    private var heldKeys = Set<UInt16>()
    private var primaryOrder: [UInt8] = []
    private var fnHeld = false

    public init() {}

    public mutating func receiveKeyDown(keyCode: UInt16, flags: UInt64, isRepeat: Bool = false) throws {
        guard !isComplete, !isRepeat, !heldKeys.contains(keyCode) else { return }
        if keyCode == 57 { throw ShortcutCaptureError.capsLockUnsupported }
        let primary = try ShortcutCapture.entries(keyCode: keyCode, flags: 0)[0].code
        var next = self
        next.updateModifiers(flags)
        next.heldKeys.insert(keyCode)
        if !next.primaryOrder.contains(primary) { next.primaryOrder.append(primary) }
        try accept(next)
    }

    public mutating func receiveKeyUp(keyCode: UInt16, flags: UInt64) throws {
        // A key already held before listening started may only produce an up, which must not create recording content.
        guard !isComplete, heldKeys.contains(keyCode) else { return }
        var next = self
        next.heldKeys.remove(keyCode)
        next.updateModifiers(flags)
        try accept(next)
    }

    public mutating func receiveFlagsChanged(keyCode: UInt16, flags: UInt64) throws {
        guard !isComplete else { return }
        if keyCode == 57 { throw ShortcutCaptureError.capsLockUnsupported }
        var next = self
        // Aggregated or synthesized flagsChanged may lack a standard modifier key code; the four modifier states come straight from flags.
        // Only an explicit Fn key code updates Fn; other key codes are not inferred as normal keys and do not reject the whole recording.
        next.updateModifiers(flags)
        if keyCode == 63 {
            next.fnHeld = flags & CGEventFlags.maskSecondaryFn.rawValue != 0
            if next.fnHeld { next.recordedModifiers.insert(1) }
        }
        try accept(next)
    }

    /// Records only the release of keys already seen; never adds new keys or modifier keys from polled state.
    /// The caller should drain recent events first and allow a short grace period, so physical state does not run ahead of pending events.
    public mutating func reconcileReleasedKeys(pressedKeyCodes: Set<UInt16>, flags: UInt64) throws {
        guard !isComplete else { return }
        var next = self
        next.heldKeys.formIntersection(pressedKeyCodes)
        next.heldModifiers.formIntersection(Self.modifiers(in: flags))
        if next.fnHeld, !pressedKeyCodes.contains(63) { next.fnHeld = false }
        try accept(next)
    }

    private mutating func updateModifiers(_ flags: UInt64) {
        heldModifiers = Self.modifiers(in: flags)
        recordedModifiers.formUnion(heldModifiers)
    }

    private static func modifiers(in flags: UInt64) -> Set<UInt8> {
        let modifiers: [(CGEventFlags, UInt8)] = [
            (.maskControl, 0xE0), (.maskAlternate, 0xE2), (.maskShift, 0xE1), (.maskCommand, 0xE3)
        ]
        return Set(modifiers.compactMap { flag, usage in flags & flag.rawValue != 0 ? usage : nil })
    }

    private mutating func accept(_ next: Self) throws {
        // Validate everything before committing; an unsupported key or a 25th entry cannot taint the earlier valid candidates.
        try MacKeyEmitter.validate(entries: next.candidate)
        self = next
        if !candidate.isEmpty, heldKeys.isEmpty, heldModifiers.isEmpty, !fnHeld { isComplete = true }
    }
}

/// Parses only single keyboard events the caller provides; never listens to the keyboard, sends events or changes configuration.
public enum ShortcutCapture {
    /// Canonical order is Control, Option, Shift, Command, main key; left/right modifier keys are stored as left.
    /// The function bit also marks F keys and navigation keys, so it cannot be recorded as the physical Fn.
    public static func entries(keyCode: UInt16, flags: UInt64) throws -> [KeyEntry] {
        guard !modifierVirtualKeys.contains(keyCode) else { throw ShortcutCaptureError.modifierOnly }
        guard let primary = primaryUsage[keyCode] else { throw ShortcutCaptureError.unsupportedKey(keyCode) }
        let modifiers: [(CGEventFlags, UInt8)] = [
            (.maskControl, 0xE0), (.maskAlternate, 0xE2), (.maskShift, 0xE1), (.maskCommand, 0xE3)
        ]
        var entries = modifiers.compactMap { flag, usage in
            flags & flag.rawValue != 0 ? KeyEntry(code: usage) : nil
        }
        entries.append(KeyEntry(code: primary))
        try MacKeyEmitter.validate(entries: entries)
        return entries
    }

    // Caps Lock and Fn are assigned by their own pickers; pressing only those keys does not make a recorded shortcut.
    private static let modifierVirtualKeys: Set<UInt16> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]

    private static let primaryUsage: [UInt16: UInt8] = {
        var result: [UInt16: UInt8] = [:]
        // Record the F series first, so Print Screen / Scroll Lock / Pause sharing a virtual key do not take over F13–F15.
        let candidates = Array(0x3A...0x45) + Array(0x68...0x6F) + Array(0x04...0x65)
        for candidate in candidates {
            let usage = UInt8(candidate)
            guard let key = MacKeyEmitter.virtualKey(for: usage),
                  !modifierVirtualKeys.contains(key), result[key] == nil else { continue }
            // For other shared codes, take the first by usage order; for example backslash 0x31 wins over Non-US # 0x32.
            result[key] = usage
        }
        return result
    }()
}
