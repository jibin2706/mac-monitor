// Renders the app icon: a blue→green gauge on a dark squircle, following the
// macOS Big Sur icon grid (824pt squircle on a 1024pt canvas, transparent
// margins). Run via assets/make-icon.sh, which builds the app icon set from it.
import AppKit

let canvas: CGFloat = 1024

func blend(_ a: NSColor, _ b: NSColor, _ t: CGFloat) -> NSColor {
    NSColor(
        red: a.redComponent + (b.redComponent - a.redComponent) * t,
        green: a.greenComponent + (b.greenComponent - a.greenComponent) * t,
        blue: a.blueComponent + (b.blueComponent - a.blueComponent) * t,
        alpha: 1)
}

let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: Int(canvas), pixelsHigh: Int(canvas),
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// Background squircle, standard icon-grid margins.
let squircle = NSBezierPath(
    roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824),
    xRadius: 185, yRadius: 185)
NSGradient(
    colors: [NSColor(calibratedRed: 0.16, green: 0.19, blue: 0.25, alpha: 1),
             NSColor(calibratedRed: 0.07, green: 0.09, blue: 0.12, alpha: 1)])!
    .draw(in: squircle, angle: -90)

// Gauge: 270° sweep, open at the bottom (225° → -45°, clockwise).
let center = NSPoint(x: 512, y: 490)
let radius: CGFloat = 250
let lineWidth: CGFloat = 88
let startAngle: CGFloat = 225
let sweep: CGFloat = 270
let progress: CGFloat = 0.66

func arc(from a: CGFloat, to b: CGFloat, color: NSColor) {
    let path = NSBezierPath()
    path.appendArc(withCenter: center, radius: radius,
                   startAngle: a, endAngle: b, clockwise: true)
    path.lineWidth = lineWidth
    path.lineCapStyle = .round
    color.setStroke()
    path.stroke()
}

// Track.
arc(from: startAngle, to: startAngle - sweep,
    color: NSColor(calibratedRed: 0.23, green: 0.26, blue: 0.33, alpha: 1))

// Progress, blue → green in small blended segments.
let blue = NSColor(calibratedRed: 0.23, green: 0.51, blue: 0.96, alpha: 1)
let green = NSColor(calibratedRed: 0.20, green: 0.83, blue: 0.60, alpha: 1)
let segments = 48
for i in 0..<segments {
    let t0 = CGFloat(i) / CGFloat(segments) * progress
    let t1 = (CGFloat(i) + 1.15) / CGFloat(segments) * progress  // slight overlap
    arc(from: startAngle - t0 * sweep, to: startAngle - min(t1, progress) * sweep,
        color: blend(blue, green, t0 / progress))
}

// Needle pointing at the progress angle, with a center hub.
let needleAngle = (startAngle - progress * sweep) * .pi / 180
let needle = NSBezierPath()
needle.move(to: center)
needle.line(to: NSPoint(x: center.x + cos(needleAngle) * (radius - lineWidth / 2 - 26),
                        y: center.y + sin(needleAngle) * (radius - lineWidth / 2 - 26)))
needle.lineWidth = 30
needle.lineCapStyle = .round
NSColor.white.setStroke()
needle.stroke()

NSColor.white.setFill()
NSBezierPath(ovalIn: NSRect(x: center.x - 42, y: center.y - 42, width: 84, height: 84)).fill()
NSColor(calibratedRed: 0.10, green: 0.12, blue: 0.16, alpha: 1).setFill()
NSBezierPath(ovalIn: NSRect(x: center.x - 20, y: center.y - 20, width: 40, height: 40)).fill()

NSGraphicsContext.restoreGraphicsState()

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
print("wrote \(out)")
