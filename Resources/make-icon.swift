// Draws the app icon. Usage: swift make-icon.swift out.png
import AppKit
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1024, pixelsHigh: 1024, bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let box = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
NSGradient(starting: NSColor(red: 0.98, green: 0.36, blue: 0.33, alpha: 1),
           ending: NSColor(red: 0.72, green: 0.08, blue: 0.2, alpha: 1))!.draw(in: box, angle: -90)
func circle(_ r: CGFloat, _ c: NSColor) {
    c.setFill(); NSBezierPath(ovalIn: NSRect(x: 512 - r, y: 512 - r, width: 2 * r, height: 2 * r)).fill()
}
circle(290, .white); circle(240, NSColor(white: 0.12, alpha: 1)); circle(165, NSColor(red: 0.16, green: 0.3, blue: 0.5, alpha: 1))
circle(85, NSColor(white: 0.06, alpha: 1))
NSColor(white: 1, alpha: 0.75).setFill(); NSBezierPath(ovalIn: NSRect(x: 545, y: 575, width: 75, height: 75)).fill()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
