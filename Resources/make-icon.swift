// Draws AppIcon.icns: swift Resources/make-icon.swift
import AppKit

func draw(_ size: CGFloat) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let scale = NSAffineTransform()
    scale.scale(by: size / 1024)
    scale.concat()

    // Everything below is drawn on a 412-point tile, y down.
    let tile = NSAffineTransform()
    tile.translateX(by: 100, yBy: 924)
    tile.scaleX(by: 2, yBy: -2)
    tile.concat()

    func color(_ hex: Int) -> NSColor {
        NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: 1)
    }
    func fill(_ path: NSBezierPath, _ top: Int, _ bottom: Int, angle: CGFloat = 90) {
        NSGradient(starting: color(top), ending: color(bottom))!.draw(in: path, angle: angle)
    }
    fill(NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: 412, height: 412), xRadius: 93, yRadius: 93), 0xFFB23E, 0xF0641E)

    // The page underneath, with the files listed on it.
    let page = NSRect(x: 104, y: 78, width: 204, height: 256)
    color(0xA93A0B).setFill()
    NSBezierPath(roundedRect: page, xRadius: 26, yRadius: 26).fill()
    color(0xFFC98F).setFill()
    for (x, y, width) in [(238.0, 236.0, 50.0), (204, 268, 84), (170, 300, 118)] {
        NSBezierPath(roundedRect: NSRect(x: x, y: y, width: width, height: 14), xRadius: 7, yRadius: 7).fill()
    }

    // The cover, peeled back from its bottom right corner along the line from `right` to `bottom`.
    let right = NSPoint(x: 308, y: 168), bottom = NSPoint(x: 142, y: 334)
    let cover = NSBezierPath()
    cover.move(to: right)
    cover.line(to: bottom)
    cover.appendArc(from: NSPoint(x: 104, y: 334), to: NSPoint(x: 104, y: 78), radius: 26)
    cover.appendArc(from: NSPoint(x: 104, y: 78), to: NSPoint(x: 308, y: 78), radius: 26)
    cover.appendArc(from: NSPoint(x: 308, y: 78), to: NSPoint(x: 308, y: 334), radius: 26)
    cover.close()
    fill(cover, 0xFFFFFF, 0xFFF1E4)

    // The peeled corner, folded over.
    let flap = NSBezierPath()
    flap.move(to: right)
    flap.curve(to: NSPoint(x: 186, y: 196), controlPoint1: NSPoint(x: 268, y: 190), controlPoint2: NSPoint(x: 226, y: 198))
    flap.curve(to: NSPoint(x: 170, y: 212), controlPoint1: NSPoint(x: 176, y: 196), controlPoint2: NSPoint(x: 170, y: 202))
    flap.curve(to: bottom, controlPoint1: NSPoint(x: 172, y: 252), controlPoint2: NSPoint(x: 164, y: 294))
    flap.close()
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = color(0x7A2A06).withAlphaComponent(0.35)
    shadow.shadowBlurRadius = size / 1024 * 28
    shadow.shadowOffset = NSSize(width: -size / 1024 * 6, height: -size / 1024 * 6)
    shadow.set()
    color(0xFFD9B0).setFill()
    flap.fill()
    NSGraphicsContext.restoreGraphicsState()
    fill(flap, 0xFFF3E6, 0xF7B87C, angle: 45)
    return rep.representation(using: .png, properties: [:])!
}

let here = URL(filePath: #filePath).deletingLastPathComponent()
let set = FileManager.default.temporaryDirectory.appending(path: "AppIcon.iconset")
try? FileManager.default.removeItem(at: set)
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    try draw(CGFloat(points)).write(to: set.appending(path: "icon_\(points)x\(points).png"))
    try draw(CGFloat(points * 2)).write(to: set.appending(path: "icon_\(points)x\(points)@2x.png"))
}
let tool = try Process.run(URL(filePath: "/usr/bin/iconutil"), arguments: ["-c", "icns", set.path, "-o", here.appending(path: "AppIcon.icns").path])
tool.waitUntilExit()
exit(tool.terminationStatus)
