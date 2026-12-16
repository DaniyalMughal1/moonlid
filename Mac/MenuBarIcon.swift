import AppKit

/// The menu-bar status icon: Moonlid's lid over a U-shaped crescent, a
/// monochrome template glyph so macOS tints it for light, dark and tinted
/// menu bars. While a device is connected (`active`: an active display
/// session) a small status dot appears at upper right; there is no dot
/// otherwise. Being a template, the dot takes the menu bar's tint, not the
/// ember colour the brand gives it elsewhere.
enum MenuBarIcon {
    static let size = NSSize(width: 18, height: 18)

    static func image(active: Bool) -> NSImage {
        let image = NSImage(size: size, flipped: true) { _ in
            draw(active: active)
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "Moonlid"
        return image
    }

    /// Drawn in an 18 × 18 pt box, y down: the brand's 24-unit glyph at 0.75.
    private static func draw(active: Bool) {
        NSColor.black.setStroke()
        NSColor.black.setFill()

        // The lid: one horizontal stroke.
        let lid = NSBezierPath()
        // y = 6.25 puts the 1.5 pt stroke on whole pixels on Retina menu bars.
        lid.move(to: NSPoint(x: 3, y: 6.25))
        lid.line(to: NSPoint(x: 15, y: 6.25))
        lid.lineWidth = 1.5
        lid.lineCapStyle = .round
        lid.stroke()

        // The crescent: the lower half of a circle under the lid (y points
        // down here, so 0° to 180° runs through the bottom).
        let crescent = NSBezierPath()
        crescent.appendArc(withCenter: NSPoint(x: 9, y: 8.4), radius: 4.6, startAngle: 0, endAngle: 180)
        crescent.lineWidth = 1.5
        crescent.lineCapStyle = .round
        crescent.stroke()

        if active {
            NSBezierPath(ovalIn: NSRect(x: 12.9, y: 1.4, width: 2.6, height: 2.6)).fill()
        }
    }
}
