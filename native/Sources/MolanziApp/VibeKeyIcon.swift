import AppKit

/// Drawn from the device's knob and three stacked keys. As a template image, the system adapts it to light and dark menu bars.
enum VibeKeyIcon {
    static let image: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.setFill()
            let body = NSBezierPath(roundedRect: NSRect(x: 3.35, y: 0.1, width: 11.3, height: 17.8),
                                    xRadius: 2.85, yRadius: 2.85)
            // Even-odd fill makes the knob and keys truly transparent so the background shows through on light and dark menu bars.
            body.windingRule = .evenOdd
            body.append(NSBezierPath(ovalIn: NSRect(x: 6.4, y: 10.9, width: 5.2, height: 5.2)))
            for y in [2.4, 5.1, 7.8] {
                body.append(NSBezierPath(roundedRect: NSRect(x: 6.4, y: y, width: 5.2, height: 1.7),
                                         xRadius: 0.65, yRadius: 0.65))
            }
            body.fill()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Vibe Key"
        return image
    }()
}
