import AppKit

let size = 1024
guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size,
                                pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
                                hasAlpha: true, isPlanar: false,
                                colorSpaceName: .deviceRGB, bytesPerRow: 0,
                                bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: rep) else {
    fatalError("Could not create icon")
}
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context
context.imageInterpolation = .high

let outer = NSBezierPath(roundedRect: NSRect(x: 40, y: 40, width: 944, height: 944),
                         xRadius: 198, yRadius: 198)
NSColor(calibratedRed: 0.095, green: 0.101, blue: 0.113, alpha: 1).setFill()
outer.fill()

let drive = NSBezierPath(roundedRect: NSRect(x: 212, y: 330, width: 600, height: 374),
                         xRadius: 46, yRadius: 46)
NSColor(calibratedRed: 0.92, green: 0.92, blue: 0.90, alpha: 1).setStroke()
drive.lineWidth = 24
drive.stroke()

let tray = NSBezierPath()
tray.move(to: NSPoint(x: 260, y: 444))
tray.line(to: NSPoint(x: 764, y: 444))
tray.lineWidth = 22
tray.lineCapStyle = .round
tray.stroke()

let light = NSBezierPath(ovalIn: NSRect(x: 687, y: 496, width: 53, height: 53))
NSColor(calibratedRed: 0.52, green: 0.79, blue: 0.63, alpha: 1).setFill()
light.fill()

context.flushGraphics()
NSGraphicsContext.restoreGraphicsState()
guard let data = rep.representation(using: .png, properties: [:]) else {
    fatalError("Could not encode icon")
}
try data.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
