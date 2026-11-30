// Draws VolumeKnob's app icon (a minimal volume knob) to a 1024px PNG.
//   swift icon.swift out.png
import AppKit

let S: CGFloat = 1024
let out = CommandLine.arguments.dropFirst().first ?? "icon.png"

let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(S), pixelsHigh: Int(S), bitsPerSample: 8,
                           samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                           bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

func color(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}
func shadow(_ blur: CGFloat, y: CGFloat, _ c: NSColor) {
    let s = NSShadow(); s.shadowBlurRadius = blur; s.shadowOffset = NSSize(width: 0, height: y); s.shadowColor = c; s.set()
}
func rad(_ deg: CGFloat) -> CGFloat { deg * .pi / 180 }

// Tile on the macOS icon grid (824pt body, 100pt margin).
let tile = NSRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = NSBezierPath(roundedRect: tile, xRadius: 186, yRadius: 186)
NSGraphicsContext.saveGraphicsState()
shadow(24, y: -10, color(0x2A2350, 0.22))
color(0xFFFFFF).setFill(); tilePath.fill()
NSGraphicsContext.restoreGraphicsState()
NSGraphicsContext.saveGraphicsState()
tilePath.addClip()
NSGradient(colors: [color(0xB9A8FF), color(0x8E9BFF)])!.draw(in: tile, angle: -90)
NSGraphicsContext.restoreGraphicsState()

let c = NSPoint(x: 512, y: 512)

// Level arc: a faint track from 7:30 to 4:30, filled about two thirds of the way.
func arc(from: CGFloat, to: CGFloat, _ col: NSColor) {
    let p = NSBezierPath()
    p.appendArc(withCenter: c, radius: 318, startAngle: from, endAngle: to, clockwise: true)
    p.lineWidth = 34; p.lineCapStyle = .round
    col.setStroke(); p.stroke()
}
arc(from: 225, to: -45, color(0xFFFFFF, 0.28))
arc(from: 225, to: 45, color(0xFFFFFF))

// Knob.
let knobR: CGFloat = 230
let knob = NSBezierPath(ovalIn: NSRect(x: c.x - knobR, y: c.y - knobR, width: knobR * 2, height: knobR * 2))
NSGraphicsContext.saveGraphicsState()
shadow(36, y: -18, color(0x3A2E8C, 0.35))
color(0xFFFFFF).setFill(); knob.fill()
NSGraphicsContext.restoreGraphicsState()
NSGradient(colors: [color(0xFFFFFF), color(0xF1EEFF)])!.draw(in: knob, angle: -90)

// Pointer dot, aimed where the arc ends.
let pa = rad(45)
let dot = NSPoint(x: c.x + 150 * cos(pa), y: c.y + 150 * sin(pa))
color(0xFF6F9F).setFill()
NSBezierPath(ovalIn: NSRect(x: dot.x - 30, y: dot.y - 30, width: 60, height: 60)).fill()

NSGraphicsContext.current = nil
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
