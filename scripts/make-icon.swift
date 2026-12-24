import AppKit
import Foundation

let destination = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
for (points, scale) in [(16,1),(16,2),(32,1),(32,2),(128,1),(128,2),(256,1),(256,2),(512,1),(512,2)] {
    let pixels = points * scale
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let factor = CGFloat(pixels) / 1024
    let transform = AffineTransform(scale: factor)
    (transform as NSAffineTransform).concat()
    let background = NSBezierPath(roundedRect: NSRect(x: 46, y: 46, width: 932, height: 932), xRadius: 216, yRadius: 216)
    NSGradient(starting: NSColor(red: 0.12, green: 0.29, blue: 0.24, alpha: 1),
               ending: NSColor(red: 0.045, green: 0.15, blue: 0.13, alpha: 1))!.draw(in: background, angle: -70)
    NSColor(red: 0.80, green: 0.94, blue: 0.64, alpha: 1).setFill()
    for (x, y, angle) in [(350.0,510.0,38.0),(670.0,510.0,-38.0)] {
        NSGraphicsContext.saveGraphicsState()
        let rotation = NSAffineTransform()
        rotation.translateX(by: x, yBy: y)
        rotation.rotate(byDegrees: angle)
        rotation.concat()
        NSBezierPath(roundedRect: NSRect(x: -68, y: -237, width: 136, height: 474), xRadius: 66, yRadius: 66).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
    NSColor(red: 0.97, green: 0.98, blue: 0.88, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: 697, y: 694, width: 98, height: 98)).fill()
    NSGraphicsContext.restoreGraphicsState()
    let name = "icon_\(points)x\(points)" + (scale == 2 ? "@2x" : "") + ".png"
    try bitmap.representation(using: .png, properties: [:])!.write(to: destination.appendingPathComponent(name))
}
