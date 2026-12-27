#!/usr/bin/env swift
import AppKit

// Draws the app icon: a stack of photo prints. It must not use Flickr's two dots, which are a trademark.
// Usage, from the root of the repository:
//   swift Scripts/make-icon.swift    then: iconutil -c icns Resources/AppIcon.iconset -o Resources/AppIcon.icns
// It also writes the asset catalog that the App Store build uses.

func color(_ hex: Int, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255,
            blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

/// Draws in a square 1024 points wide, following Apple's grid: an 824-point body with a margin for its shadow.
func draw() {
    let body = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = color(0x000000, 0.3)
    shadow.shadowOffset = NSSize(width: 0, height: -10)
    shadow.shadowBlurRadius = 20
    shadow.set()
    color(0x0F4C4A).setFill()
    body.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: color(0x1F8A7D), ending: color(0x0B3B40))!.draw(in: body, angle: -90)
    body.addClip()

    print(angle: 11, paper: color(0xD5E3DC), picture: nil)
    print(angle: -5, paper: color(0xFFFDF7), picture: scenery)
}

/// One print, turned about the middle of the icon.
func print(angle: CGFloat, paper: NSColor, picture: ((NSRect) -> Void)?) {
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    let turn = NSAffineTransform()
    turn.translateX(by: 512, yBy: 512)
    turn.rotate(byDegrees: angle)
    turn.concat()
    let sheet = NSRect(x: -270, y: -235, width: 540, height: 470)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = color(0x000000, 0.35)
    shadow.shadowOffset = NSSize(width: 0, height: -12)
    shadow.shadowBlurRadius = 30
    shadow.set()
    paper.setFill()
    NSBezierPath(roundedRect: sheet, xRadius: 26, yRadius: 26).fill()
    NSGraphicsContext.restoreGraphicsState()
    guard let picture else { return }
    let frame = sheet.insetBy(dx: 36, dy: 36)
    NSBezierPath(roundedRect: frame, xRadius: 10, yRadius: 10).addClip()
    picture(frame)
}

func scenery(_ frame: NSRect) {
    NSGradient(starting: color(0xFFE3A3), ending: color(0xF59E5B))!.draw(in: frame, angle: 90)
    color(0xFFF8E1).setFill()
    NSBezierPath(ovalIn: NSRect(x: frame.maxX - 165, y: frame.maxY - 160, width: 100, height: 100)).fill()
    for (peaks, hill) in [
        ([(0.0, 0.35), (0.3, 0.72), (0.6, 0.36), (0.78, 0.55), (1.0, 0.3)], color(0x3E8E84)),
        ([(0.0, 0.18), (0.22, 0.34), (0.5, 0.14), (0.75, 0.4), (1.0, 0.2)], color(0x17504F)),
    ] as [([(CGFloat, CGFloat)], NSColor)] {
        let path = NSBezierPath()
        path.move(to: frame.origin)
        for (x, y) in peaks { path.line(to: NSPoint(x: frame.minX + x * frame.width, y: frame.minY + y * frame.height)) }
        path.line(to: NSPoint(x: frame.maxX, y: frame.minY))
        path.close()
        hill.setFill()
        path.fill()
    }
}

/// Exactly this many pixels, whatever screen this Mac has.
func png(pixels: Int) -> Data {
    let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    )!.retagging(with: .sRGB)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    NSGraphicsContext.current!.imageInterpolation = .high
    let scale = NSAffineTransform()
    scale.scale(by: CGFloat(pixels) / 1024)
    scale.concat()
    draw()
    NSGraphicsContext.current = nil
    return bitmap.representation(using: .png, properties: [:])!
}

let iconset = URL(fileURLWithPath: "Resources/AppIcon.iconset")
let catalog = URL(fileURLWithPath: "AppStore/Assets.xcassets")
let appIcon = catalog.appendingPathComponent("AppIcon.appiconset")
for folder in [iconset, appIcon] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }

var images: [[String: String]] = []
for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        let data = png(pixels: points * scale)
        try data.write(to: iconset.appendingPathComponent(name))
        try data.write(to: appIcon.appendingPathComponent(name))
        images.append(["idiom": "mac", "size": "\(points)x\(points)", "scale": "\(scale)x", "filename": name])
    }
}
let info: [String: Any] = ["author": "xcode", "version": 1]
for (folder, contents) in [(catalog, ["info": info]), (appIcon, ["images": images, "info": info])] as [(URL, [String: Any])] {
    try JSONSerialization.data(withJSONObject: contents, options: [.prettyPrinted, .sortedKeys])
        .write(to: folder.appendingPathComponent("Contents.json"))
}
Swift.print("wrote \(images.count) icon sizes")
