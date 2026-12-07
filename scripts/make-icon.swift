#!/usr/bin/env swift
// Draws the app icon and writes Resources/AppIcon.icns.
// Usage: scripts/make-icon.swift
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let srgb = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

// A speech bubble with a check, on a 1024-point canvas with y pointing down.
func bubble() -> CGPath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: 350, y: 264))
    p.addArc(tangent1End: CGPoint(x: 784, y: 264), tangent2End: CGPoint(x: 784, y: 664), radius: 110)
    p.addArc(tangent1End: CGPoint(x: 784, y: 664), tangent2End: CGPoint(x: 240, y: 664), radius: 110)
    p.addLine(to: CGPoint(x: 450, y: 664))
    p.addLine(to: CGPoint(x: 330, y: 760))
    p.addLine(to: CGPoint(x: 350, y: 664))
    p.addArc(tangent1End: CGPoint(x: 240, y: 664), tangent2End: CGPoint(x: 240, y: 264), radius: 110)
    p.addArc(tangent1End: CGPoint(x: 240, y: 264), tangent2End: CGPoint(x: 784, y: 264), radius: 110)
    p.closeSubpath()
    return p
}

func check() -> CGPath {
    let p = CGMutablePath()
    p.addLines(between: [CGPoint(x: 392, y: 468), CGPoint(x: 476, y: 550), CGPoint(x: 640, y: 386)])
    return p
}

func render(pixels: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0, space: srgb,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let px = CGFloat(pixels)
    ctx.translateBy(x: 0, y: px)
    ctx.scaleBy(x: px / 1024, y: -px / 1024)
    // The bubble spans x 240...784 and y 264...760: scale it to the standard 824-point width, centred.
    let k: CGFloat = 824 / 544
    ctx.translateBy(x: 100, y: (1024 - 496 * k) / 2)
    ctx.scaleBy(x: k, y: k)
    ctx.translateBy(x: -240, y: -264)

    // Shadow offsets and blur are in pixels, unaffected by the transform.
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -0.012 * px), blur: 0.03 * px, color: color(0x000000, alpha: 0.4))
    ctx.beginTransparencyLayer(auxiliaryInfo: nil)
    ctx.saveGState()
    ctx.addPath(bubble())
    ctx.clip()
    let green = CGGradient(colorsSpace: srgb, colors: [color(0x6BE07F), color(0x34C759), color(0x1E9443)] as CFArray,
                           locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(green, start: CGPoint(x: 0, y: 264), end: CGPoint(x: 0, y: 760), options: [])
    ctx.restoreGState()
    ctx.endTransparencyLayer()
    ctx.restoreGState()

    ctx.setShadow(offset: CGSize(width: 0, height: -0.006 * px), blur: 0.012 * px, color: color(0x004619, alpha: 0.35))
    ctx.addPath(check())
    ctx.setStrokeColor(color(0xFFFFFF))
    ctx.setLineWidth(56)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()
    return ctx.makeImage()!
}

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(UUID().uuidString).iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: iconset) }

for points in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
        let dest = CGImageDestinationCreateWithURL(iconset.appendingPathComponent(name) as CFURL,
                                                   UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, render(pixels: points * scale), nil)
        guard CGImageDestinationFinalize(dest) else { fatalError("Couldn't write \(name)") }
    }
}

let output = root.appendingPathComponent("Resources/AppIcon.icns")
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else { fatalError("iconutil failed") }
print("Wrote \(output.path)")
