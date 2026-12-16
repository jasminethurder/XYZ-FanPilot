// Renders the XYZ FanPilot app icon (1024×1024 PNG) with AppKit.
// usage: swift scripts/make-icon.swift <output.png>
import AppKit

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"
let size: CGFloat = 1024
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()
let ctx = NSGraphicsContext.current!.cgContext

// Squircle background with a cool→warm diagonal gradient.
let inset: CGFloat = 100
let rect = CGRect(x: inset, y: inset, width: size - 2 * inset, height: size - 2 * inset)
let path = NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185)
ctx.saveGState()
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
shadow.shadowOffset = NSSize(width: 0, height: -12)
shadow.shadowBlurRadius = 30
shadow.set()
NSColor.black.setFill()
path.fill()
ctx.restoreGState()

path.addClip()
let gradient = NSGradient(colors: [
    NSColor(calibratedHue: 0.60, saturation: 0.85, brightness: 0.35, alpha: 1),
    NSColor(calibratedHue: 0.55, saturation: 0.85, brightness: 0.62, alpha: 1),
    NSColor(calibratedHue: 0.50, saturation: 0.75, brightness: 0.80, alpha: 1),
])!
gradient.draw(in: rect, angle: 70)

// Temperature curve along the bottom (cool → hot).
let curve = NSBezierPath()
curve.move(to: NSPoint(x: rect.minX, y: rect.minY + 150))
curve.curve(to: NSPoint(x: rect.maxX, y: rect.minY + 420),
            controlPoint1: NSPoint(x: rect.minX + 330, y: rect.minY + 150),
            controlPoint2: NSPoint(x: rect.maxX - 260, y: rect.minY + 300))
curve.line(to: NSPoint(x: rect.maxX, y: rect.minY))
curve.line(to: NSPoint(x: rect.minX, y: rect.minY))
curve.close()
NSGradient(colors: [
    NSColor(calibratedHue: 0.45, saturation: 0.7, brightness: 0.9, alpha: 0.35),
    NSColor(calibratedHue: 0.12, saturation: 0.85, brightness: 1.0, alpha: 0.55),
    NSColor(calibratedHue: 0.0, saturation: 0.85, brightness: 1.0, alpha: 0.7),
])!.draw(in: curve, angle: 0)

// Fan blades (SF Symbol) in white.
let config = NSImage.SymbolConfiguration(pointSize: 470, weight: .regular)
    .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
if let fan = NSImage(systemSymbolName: "fanblades.fill", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
    let s = fan.size
    let r = NSRect(x: (size - s.width) / 2, y: (size - s.height) / 2 + 40, width: s.width, height: s.height)
    ctx.saveGState()
    let glow = NSShadow()
    glow.shadowColor = NSColor.black.withAlphaComponent(0.25)
    glow.shadowOffset = NSSize(width: 0, height: -8)
    glow.shadowBlurRadius = 20
    glow.set()
    fan.draw(in: r)
    ctx.restoreGState()
}
image.unlockFocus()

guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
      let png = rep.representation(using: .png, properties: [:]) else { fatalError("render failed") }
try! png.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
