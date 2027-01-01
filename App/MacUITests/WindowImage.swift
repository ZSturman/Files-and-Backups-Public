import AppKit
import XCTest

/// XCUIElement.screenshot() fails ("Image creation failed") for a window on
/// any display but the main one, while whole-display screenshots work, so such
/// a window is cropped from its display's screenshot. XCUIScreen.screens and
/// NSScreen.screens both list the main display first and are matched in order.
func windowImage(_ window: XCUIElement) -> NSImage {
    let frame = window.frame
    let displays = NSScreen.screens.map(\.frame)
    let mainHeight = displays.first?.height ?? 0
    // AppKit frames grow up from the main display's bottom edge; XCUI frames grow down from its top.
    let flipped = displays.map { CGRect(x: $0.minX, y: mainHeight - $0.maxY, width: $0.width, height: $0.height) }
    guard let index = flipped.firstIndex(where: { $0.contains(CGPoint(x: frame.midX, y: frame.midY)) }), index > 0,
          index < XCUIScreen.screens.count,
          let full = XCUIScreen.screens[index].screenshot().image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        return window.screenshot().image
    }
    let display = flipped[index]
    let scale = CGFloat(full.width) / display.width
    let crop = CGRect(x: (frame.minX - display.minX) * scale, y: (frame.minY - display.minY) * scale,
                      width: frame.width * scale, height: frame.height * scale)
    guard let cropped = full.cropping(to: crop) else { return window.screenshot().image }
    return NSImage(cgImage: cropped, size: frame.size)
}
