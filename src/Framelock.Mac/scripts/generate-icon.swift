#!/usr/bin/env swift
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// Generates Framelock's crisp macOS app iconset (squircle #0D0E12 + #5B8CFF frame + #FF3B4E dot).
guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate-icon.swift <output.iconset>\n", stderr)
    exit(1)
}
let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let specs: [(name: String, px: Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024)
]

let cs = CGColorSpaceCreateDeviceRGB()

for spec in specs {
    let s = CGFloat(spec.px)
    guard let ctx = CGContext(
        data: nil, width: spec.px, height: spec.px,
        bitsPerComponent: 8, bytesPerRow: 0, space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { exit(2) }

    // Outer macOS icon margin (~8.5% pad)
    let pad = s * 0.085
    let card = CGRect(x: pad, y: pad, width: s - pad * 2, height: s - pad * 2)
    let cardRadius = card.width * 0.225

    // Subtle dark gradient squircle
    let bgPath = CGPath(roundedRect: card, cornerWidth: cardRadius, cornerHeight: cardRadius, transform: nil)
    ctx.saveGState()
    ctx.addPath(bgPath)
    ctx.clip()
    let grad = CGGradient(
        colorsSpace: cs,
        colors: [
            CGColor(srgbRed: 0.095, green: 0.106, blue: 0.140, alpha: 1),
            CGColor(srgbRed: 0.050, green: 0.055, blue: 0.072, alpha: 1)
        ] as CFArray,
        locations: [0, 1]
    )!
    ctx.drawLinearGradient(grad, start: CGPoint(x: s/2, y: card.maxY), end: CGPoint(x: s/2, y: card.minY), options: [])
    ctx.restoreGState()

    // Crisp border
    ctx.addPath(bgPath)
    ctx.setStrokeColor(CGColor(srgbRed: 0.18, green: 0.21, blue: 0.27, alpha: 1))
    ctx.setLineWidth(max(1, s * 0.015))
    ctx.strokePath()

    // Framelock accent frame (#5B8CFF)
    let frameInset = s * 0.24
    let frameRect = CGRect(x: frameInset, y: frameInset, width: s - frameInset * 2, height: s - frameInset * 2)
    let framePath = CGPath(roundedRect: frameRect, cornerWidth: frameRect.width * 0.24, cornerHeight: frameRect.width * 0.24, transform: nil)
    ctx.addPath(framePath)
    ctx.setStrokeColor(CGColor(srgbRed: 0.357, green: 0.549, blue: 1.0, alpha: 1))
    ctx.setLineWidth(max(1.5, s * 0.068))
    ctx.strokePath()

    // Vibrant recording center dot (#FF3B4E) with subtle glow
    let dotSize = s * 0.22
    let dotRect = CGRect(x: (s - dotSize) / 2, y: (s - dotSize) / 2, width: dotSize, height: dotSize)
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: s * 0.07, color: CGColor(srgbRed: 1.0, green: 0.23, blue: 0.31, alpha: 0.65))
    ctx.setFillColor(CGColor(srgbRed: 1.0, green: 0.231, blue: 0.306, alpha: 1))
    ctx.fillEllipse(in: dotRect)
    ctx.restoreGState()

    guard let img = ctx.makeImage() else { exit(3) }
    let fileURL = outDir.appendingPathComponent(spec.name)
    guard let dest = CGImageDestinationCreateWithURL(fileURL as CFURL, UTType.png.identifier as CFString, 1, nil) else { exit(4) }
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else { exit(5) }
}
