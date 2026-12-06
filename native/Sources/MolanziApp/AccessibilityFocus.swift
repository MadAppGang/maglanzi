import AppKit
import ApplicationServices

/// Reads and sets the text focus of other applications. Every call gives up after half a second,
/// so an application that does not answer cannot hold up the caller.
enum AccessibilityFocus {
    private static let timeout: Float = 0.5

    /// The element with the keyboard focus in an application, if Accessibility can see it.
    static func focusedElement(of process: pid_t) -> AXUIElement? {
        let application = AXUIElementCreateApplication(process)
        AXUIElementSetMessagingTimeout(application, timeout)
        guard let value = attribute(application, kAXFocusedUIElementAttribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let element = value as! AXUIElement
        AXUIElementSetMessagingTimeout(element, timeout)
        return element
    }

    static func role(_ element: AXUIElement) -> String? { attribute(element, kAXRoleAttribute) as? String }

    static func value(_ element: AXUIElement) -> String? { attribute(element, kAXValueAttribute) as? String }

    /// The selection in UTF-16 units; empty at the caret.
    static func selection(_ element: AXUIElement) -> Range<Int>? {
        guard let value = attribute(element, kAXSelectedTextRangeAttribute), CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var range = CFRange()
        guard AXValueGetValue(value as! AXValue, .cfRange, &range), range.location >= 0, range.length >= 0 else { return nil }
        return range.location..<(range.location + range.length)
    }

    static func canSelect(_ element: AXUIElement) -> Bool {
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, kAXSelectedTextRangeAttribute as CFString, &settable) == .success && settable.boolValue
    }

    /// Sets the selection and reads it back; true only when the application took it.
    static func select(_ element: AXUIElement, location: Int, length: Int) -> Bool {
        var range = CFRange(location: location, length: length)
        guard let value = AXValueCreate(.cfRange, &range),
              AXUIElementSetAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, value) == .success else { return false }
        return selection(element) == location..<(location + length)
    }

    /// The caret's rectangle in screen coordinates with the origin at the bottom left, as windows use.
    static func caretRect(_ element: AXUIElement) -> NSRect? {
        guard let selection = selection(element) else { return nil }
        // Some applications only measure a range that holds a character, so the one before the caret stands in.
        let ranges = [CFRange(location: selection.lowerBound, length: selection.count),
                      CFRange(location: max(0, selection.lowerBound - 1), length: 1)]
        for var range in ranges {
            guard let parameter = AXValueCreate(.cfRange, &range) else { continue }
            var result: CFTypeRef?
            guard AXUIElementCopyParameterizedAttributeValue(element, kAXBoundsForRangeParameterizedAttribute as CFString, parameter, &result) == .success,
                  let result, CFGetTypeID(result) == AXValueGetTypeID() else { continue }
            var rect = CGRect.zero
            guard AXValueGetValue(result as! AXValue, .cgRect, &rect), rect.origin != .zero || rect.size != .zero else { continue }
            if range.location != selection.lowerBound { rect.origin.x = rect.maxX; rect.size.width = 0 }
            return flipped(rect)
        }
        return nil
    }

    /// Accessibility measures from the top left of the main screen; windows from its bottom left.
    private static func flipped(_ rect: CGRect) -> NSRect {
        let height = NSScreen.screens.first?.frame.height ?? 0
        return NSRect(x: rect.minX, y: height - rect.maxY, width: rect.width, height: rect.height)
    }

    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }
}
