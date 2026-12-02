import Foundation

/// Studio's online mode reports physical controls on the vendor channel, not as standard HID key codes.
struct VendorKeyEvent: Equatable, Sendable {
    let index: Int
    let pressed: Bool

    static func decode(_ frame: [UInt8]) -> VendorKeyEvent? {
        guard frame.count >= 5, frame[0] & 0x1f == 0x0b, frame[1] == 0x10,
              frame[3] <= 1, frame[4] < 6 else { return nil }
        // AU05 uses isSwitchKeyIndex in Studio; [2] is the logical action number and cannot be used as a key code.
        return VendorKeyEvent(index: Int(frame[4]), pressed: frame[3] == 1)
    }
}
