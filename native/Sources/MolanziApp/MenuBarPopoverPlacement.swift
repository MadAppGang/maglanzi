import AppKit

/// Uses global screen coordinates so the whole popover, arrow included, sits below the menu bar and notch.
enum MenuBarPopoverPlacement {
    static func constrainedFrame(_ frame: NSRect, anchor: NSRect, screenFrame: NSRect,
                                 visibleFrame: NSRect, safeTop: CGFloat) -> NSRect {
        let gap: CGFloat = 4
        let top = min(anchor.minY, visibleFrame.maxY, screenFrame.maxY - safeTop) - gap
        var result = frame
        result.origin.y = min(frame.maxY, top) - frame.height
        // With multiple displays, don't use the main screen's coordinates; the left and right bounds also come from the icon's screen.
        result.origin.x = max(visibleFrame.minX,
                              min(frame.minX, visibleFrame.maxX - frame.width))
        return result
    }
}
