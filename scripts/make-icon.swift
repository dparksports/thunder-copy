import AppKit

// Draws the ThunderCopy icon: a lightning bolt on a blue gradient, inside the
// rounded square macOS uses. No asset catalog or Xcode needed.
//
//   swift scripts/make-icon.swift scripts/AppIcon.icns
let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    print("usage: swift scripts/make-icon.swift <output.icns>")
    exit(64)
}
let output = URL(fileURLWithPath: arguments[1])
let set = output.deletingPathExtension().appendingPathExtension("iconset")
try? FileManager.default.removeItem(at: set)
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)

func render(_ pixels: Int) -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8,
                                  samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                  bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)

    // Icons sit a little inside their canvas, as the system's own do.
    let side = CGFloat(pixels)
    let body = NSRect(x: 0, y: 0, width: side, height: side).insetBy(dx: side * 0.10, dy: side * 0.10)
    let corner = body.width * 0.2237
    let shape = NSBezierPath(roundedRect: body, xRadius: corner, yRadius: corner)
    NSGradient(colors: [NSColor(red: 0.20, green: 0.55, blue: 1.00, alpha: 1),
                        NSColor(red: 0.36, green: 0.25, blue: 0.92, alpha: 1)])!
        .draw(in: shape, angle: -90)

    // A soft shadow under the bolt so it stands off the gradient.
    NSGraphicsContext.current?.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
    shadow.shadowBlurRadius = side * 0.04
    shadow.shadowOffset = NSSize(width: 0, height: -side * 0.015)
    shadow.set()
    bolt(in: body).fill()
    NSGraphicsContext.current?.restoreGraphicsState()

    NSGradient(colors: [NSColor.white, NSColor(white: 0.88, alpha: 1)])!
        .draw(in: bolt(in: body), angle: -90)

    NSGraphicsContext.restoreGraphicsState()
    return bitmap.representation(using: .png, properties: [:])!
}

func bolt(in body: NSRect) -> NSBezierPath {
    // In unit coordinates of the rounded square, top-left origin.
    let points = [(0.56, 0.07), (0.27, 0.55), (0.465, 0.55), (0.41, 0.93), (0.735, 0.42), (0.525, 0.42)]
    let path = NSBezierPath()
    for (index, point) in points.enumerated() {
        let x = body.minX + body.width * CGFloat(point.0)
        let y = body.maxY - body.height * CGFloat(point.1)
        if index == 0 { path.move(to: NSPoint(x: x, y: y)) } else { path.line(to: NSPoint(x: x, y: y)) }
    }
    path.close()
    path.lineJoinStyle = .round
    path.lineCapStyle = .round
    return path
}

let sizes: [(points: Int, scale: Int)] = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2), (256, 1), (256, 2), (512, 1), (512, 2)]
for size in sizes {
    let pixels = size.points * size.scale
    let name = size.scale == 1 ? "icon_\(size.points)x\(size.points).png" : "icon_\(size.points)x\(size.points)@2x.png"
    try! render(pixels).write(to: set.appendingPathComponent(name))
}

let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", set.path, "-o", output.path]
try! process.run()
process.waitUntilExit()
guard process.terminationStatus == 0 else {
    print("iconutil failed with status \(process.terminationStatus)")
    exit(1)
}
try? FileManager.default.removeItem(at: set)
print("wrote \(output.path)")
