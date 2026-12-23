#!/usr/bin/env swift
import AppKit

// Draws the app icon from scratch so the repo carries no binary assets.
// Run via Scripts/build-app.sh; output lands in Resources/AppIcon.icns.

func drawIcon(size: CGFloat) -> NSImage {
    let image = NSImage(size: NSSize(width: size, height: size))
    image.lockFocus()
    defer { image.unlockFocus() }

    let rect = NSRect(x: 0, y: 0, width: size, height: size)
    let inset = size * 0.06
    let body = rect.insetBy(dx: inset, dy: inset)
    let path = NSBezierPath(roundedRect: body, xRadius: size * 0.22, yRadius: size * 0.22)

    NSGradient(
        colors: [
            NSColor(calibratedRed: 0.09, green: 0.12, blue: 0.20, alpha: 1),
            NSColor(calibratedRed: 0.05, green: 0.06, blue: 0.11, alpha: 1),
        ]
    )?.draw(in: path, angle: -90)

    // The two Flickr dots, magenta and blue.
    let dotRadius = size * 0.115
    let centerY = size * 0.50
    let offset = size * 0.145
    for (index, color) in [
        NSColor(calibratedRed: 1.0, green: 0.0, blue: 0.51, alpha: 1),
        NSColor(calibratedRed: 0.0, green: 0.39, blue: 1.0, alpha: 1),
    ].enumerated() {
        let x = size / 2 + (index == 0 ? -offset : offset)
        let dot = NSBezierPath(ovalIn: NSRect(
            x: x - dotRadius, y: centerY - dotRadius,
            width: dotRadius * 2, height: dotRadius * 2
        ))
        color.setFill()
        dot.fill()
    }

    return image
}

let iconset = URL(fileURLWithPath: "Resources/AppIcon.iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

let variants: [(name: String, pixels: CGFloat)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]

for variant in variants {
    let image = drawIcon(size: variant.pixels)
    guard let tiff = image.tiffRepresentation,
          let bitmap = NSBitmapImageRep(data: tiff),
          let png = bitmap.representation(using: .png, properties: [:]) else {
        fatalError("could not render \(variant.name)")
    }
    try png.write(to: iconset.appendingPathComponent("\(variant.name).png"))
}

print("wrote \(variants.count) icon variants")
