#!/usr/bin/env swift

import AppKit
import CoreGraphics
import Foundation

// MARK: - Standalone macOS AppIcon (.icns) Generator for btScreen
// Renders a refined macOS squircle icon featuring a deep sapphire-to-cyan gradient,
// minimalist keyboard silhouette, iPhone frame with glowing AssistiveTouch dot,
// and a crisp Bluetooth glyph bridging them.

let outputPath: String = {
    if CommandLine.arguments.count > 1 {
        return CommandLine.arguments[1]
    }
    return "build/AppIcon.icns"
}()

let outputURL = URL(fileURLWithPath: outputPath).standardizedFileURL
let parentDir = outputURL.deletingLastPathComponent()
let iconsetURL = parentDir.appendingPathComponent("AppIcon.iconset", isDirectory: true)

let fileManager = FileManager.default
try fileManager.createDirectory(at: parentDir, withIntermediateDirectories: true)
if fileManager.fileExists(atPath: iconsetURL.path) {
    try fileManager.removeItem(at: iconsetURL)
}
try fileManager.createDirectory(at: iconsetURL, withIntermediateDirectories: true)

struct IconSpec {
    let filename: String
    let pixels: Int
}

let specs: [IconSpec] = [
    IconSpec(filename: "icon_16x16.png", pixels: 16),
    IconSpec(filename: "icon_16x16@2x.png", pixels: 32),
    IconSpec(filename: "icon_32x32.png", pixels: 32),
    IconSpec(filename: "icon_32x32@2x.png", pixels: 64),
    IconSpec(filename: "icon_128x128.png", pixels: 128),
    IconSpec(filename: "icon_128x128@2x.png", pixels: 256),
    IconSpec(filename: "icon_256x256.png", pixels: 256),
    IconSpec(filename: "icon_256x256@2x.png", pixels: 512),
    IconSpec(filename: "icon_512x512.png", pixels: 512),
    IconSpec(filename: "icon_512x512@2x.png", pixels: 1024)
]

func roundedRectPath(_ rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func renderIcon(pixels: Int) -> Data? {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    guard let context = CGContext(
        data: nil,
        width: pixels,
        height: pixels,
        bitsPerComponent: 8,
        bytesPerRow: pixels * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        return nil
    }

    // Work in normalized 1024x1024 coordinate space (CoreGraphics origin at bottom-left)
    let scale = CGFloat(pixels) / 1024.0
    context.scaleBy(x: scale, y: scale)
    context.setAllowsAntialiasing(true)
    context.setShouldAntialias(true)
    context.interpolationQuality = .high

    // 1. Apple macOS icon grid squircle bounds (824x824 centered inside 1024x1024)
    let tileRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tileRadius: CGFloat = 186
    let tilePath = roundedRectPath(tileRect, radius: tileRadius)

    // Outer ambient shadow
    context.saveGState()
    context.setShadow(
        offset: CGSize(width: 0, height: -18),
        blur: 36,
        color: CGColor(red: 0.03, green: 0.08, blue: 0.22, alpha: 0.36)
    )
    context.addPath(tilePath)
    context.setFillColor(CGColor(red: 0.08, green: 0.22, blue: 0.56, alpha: 1.0))
    context.fillPath()
    context.restoreGState()

    // Clip to squircle interior
    context.saveGState()
    context.addPath(tilePath)
    context.clip()

    // 2. Rich deep sapphire -> electric ocean -> vibrant cyan gradient
    let bgColors = [
        CGColor(red: 0.06, green: 0.14, blue: 0.44, alpha: 1.0),
        CGColor(red: 0.12, green: 0.38, blue: 0.92, alpha: 1.0),
        CGColor(red: 0.04, green: 0.72, blue: 0.91, alpha: 1.0)
    ] as CFArray
    if let bgGradient = CGGradient(colorsSpace: colorSpace, colors: bgColors, locations: [0.0, 0.52, 1.0]) {
        context.drawLinearGradient(
            bgGradient,
            start: CGPoint(x: 140, y: 120),
            end: CGPoint(x: 880, y: 910),
            options: []
        )
    }

    // Subtle top-left glass sheen radial glow
    let sheenColors = [
        CGColor(red: 0.55, green: 0.90, blue: 1.0, alpha: 0.30),
        CGColor(red: 0.55, green: 0.90, blue: 1.0, alpha: 0.0)
    ] as CFArray
    if let sheenGradient = CGGradient(colorsSpace: colorSpace, colors: sheenColors, locations: [0.0, 1.0]) {
        context.drawRadialGradient(
            sheenGradient,
            startCenter: CGPoint(x: 280, y: 800),
            startRadius: 20,
            endCenter: CGPoint(x: 280, y: 800),
            endRadius: 520,
            options: []
        )
    }

    // 3. Subtle wireless signal arcs in upper-left connecting keyboard to iPhone
    context.saveGState()
    context.setLineCap(.round)
    for (idx, radius) in [CGFloat(110), CGFloat(158)].enumerated() {
        context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: idx == 0 ? 0.36 : 0.20))
        context.setLineWidth(14)
        context.addArc(
            center: CGPoint(x: 345, y: 545),
            radius: radius,
            startAngle: .pi * 0.42,
            endAngle: .pi * 0.85,
            clockwise: false
        )
        context.strokePath()
    }
    context.restoreGState()

    // 4. Minimalist iPhone silhouette (upper-right)
    let phoneRect = CGRect(x: 545, y: 405, width: 268, height: 420)
    let phonePath = roundedRectPath(phoneRect, radius: 52)

    context.saveGState()
    context.setShadow(
        offset: CGSize(width: 0, height: -12),
        blur: 24,
        color: CGColor(red: 0.02, green: 0.08, blue: 0.25, alpha: 0.32)
    )
    context.addPath(phonePath)
    context.setFillColor(CGColor(red: 0.07, green: 0.13, blue: 0.26, alpha: 0.92))
    context.fillPath()
    context.restoreGState()

    // iPhone bright glass bezel
    context.addPath(phonePath)
    context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.88))
    context.setLineWidth(14)
    context.strokePath()

    // Dynamic Island pill
    let islandRect = CGRect(x: 633, y: 778, width: 92, height: 22)
    context.addPath(roundedRectPath(islandRect, radius: 11))
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.25))
    context.fillPath()

    // Subtle chat bubble bars inside iPhone screen
    let bubble1 = CGRect(x: 584, y: 696, width: 128, height: 28)
    context.addPath(roundedRectPath(bubble1, radius: 14))
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.22))
    context.fillPath()

    let bubble2 = CGRect(x: 642, y: 648, width: 132, height: 28)
    context.addPath(roundedRectPath(bubble2, radius: 14))
    context.setFillColor(CGColor(red: 0.11, green: 0.84, blue: 0.56, alpha: 0.55))
    context.fillPath()

    // Glowing emerald AssistiveTouch pointer dot on iPhone screen
    let cursorCenter = CGPoint(x: 692, y: 562)
    let cursorGlowColors = [
        CGColor(red: 0.10, green: 0.90, blue: 0.58, alpha: 0.60),
        CGColor(red: 0.10, green: 0.90, blue: 0.58, alpha: 0.0)
    ] as CFArray
    if let cursorGlow = CGGradient(colorsSpace: colorSpace, colors: cursorGlowColors, locations: [0.0, 1.0]) {
        context.drawRadialGradient(
            cursorGlow,
            startCenter: cursorCenter,
            startRadius: 10,
            endCenter: cursorCenter,
            endRadius: 64,
            options: []
        )
    }
    context.addArc(center: cursorCenter, radius: 24, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    context.setFillColor(CGColor(red: 0.12, green: 0.88, blue: 0.56, alpha: 0.95))
    context.fillPath()
    context.addArc(center: cursorCenter, radius: 24, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.95))
    context.setLineWidth(6)
    context.strokePath()

    // 5. Frosted minimalist keyboard silhouette (lower-left foreground)
    let kbRect = CGRect(x: 186, y: 214, width: 516, height: 276)
    let kbPath = roundedRectPath(kbRect, radius: 46)

    context.saveGState()
    context.setShadow(
        offset: CGSize(width: 0, height: -14),
        blur: 28,
        color: CGColor(red: 0.02, green: 0.09, blue: 0.28, alpha: 0.34)
    )
    context.addPath(kbPath)
    context.setFillColor(CGColor(red: 0.96, green: 0.98, blue: 1.0, alpha: 0.95))
    context.fillPath()
    context.restoreGState()

    // Keyboard keycap grid (2 rows + wide spacebar)
    let keyFill = CGColor(red: 0.12, green: 0.36, blue: 0.84, alpha: 0.84)
    let accentKeyFill = CGColor(red: 0.06, green: 0.66, blue: 0.86, alpha: 0.92)

    let keyW: CGFloat = 56
    let keyH: CGFloat = 48
    let gapX: CGFloat = 18
    let startX: CGFloat = 228

    // Row 1 (top)
    for col in 0..<6 {
        let x = startX + CGFloat(col) * (keyW + gapX)
        let rect = CGRect(x: x, y: 400, width: keyW, height: keyH)
        context.addPath(roundedRectPath(rect, radius: 13))
        context.setFillColor(keyFill)
        context.fillPath()
    }

    // Row 2 (middle)
    for col in 0..<6 {
        let x = startX + CGFloat(col) * (keyW + gapX)
        let rect = CGRect(x: x, y: 332, width: keyW, height: keyH)
        context.addPath(roundedRectPath(rect, radius: 13))
        context.setFillColor(col == 5 ? accentKeyFill : keyFill)
        context.fillPath()
    }

    // Row 3: Left mod, Spacebar, Right mod
    let leftMod = CGRect(x: startX, y: 262, width: 84, height: 48)
    let spacebar = CGRect(x: startX + 84 + gapX, y: 262, width: 224, height: 48)
    let rightMod = CGRect(x: startX + 84 + gapX + 224 + gapX, y: 262, width: 84, height: 48)

    context.addPath(roundedRectPath(leftMod, radius: 13))
    context.setFillColor(keyFill)
    context.fillPath()

    context.addPath(roundedRectPath(spacebar, radius: 14))
    context.setFillColor(accentKeyFill)
    context.fillPath()

    context.addPath(roundedRectPath(rightMod, radius: 13))
    context.setFillColor(keyFill)
    context.fillPath()

    // 6. Crisp Bluetooth Rune badge centered at upper-left
    let btCenter = CGPoint(x: 345, y: 668)
    context.saveGState()
    context.setShadow(
        offset: CGSize(width: 0, height: -6),
        blur: 14,
        color: CGColor(red: 0.02, green: 0.08, blue: 0.25, alpha: 0.28)
    )
    context.addArc(center: btCenter, radius: 66, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.22))
    context.fillPath()
    context.addArc(center: btCenter, radius: 66, startAngle: 0, endAngle: .pi * 2, clockwise: false)
    context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.45))
    context.setLineWidth(4)
    context.strokePath()
    context.restoreGState()

    // Classic Bluetooth rune polyline
    let rune = CGMutablePath()
    let cx = btCenter.x
    let cy = btCenter.y
    rune.move(to: CGPoint(x: cx - 22, y: cy + 20))
    rune.addLine(to: CGPoint(x: cx + 22, y: cy - 20))
    rune.addLine(to: CGPoint(x: cx, y: cy - 42))
    rune.addLine(to: CGPoint(x: cx, y: cy + 42))
    rune.addLine(to: CGPoint(x: cx + 22, y: cy + 20))
    rune.addLine(to: CGPoint(x: cx - 22, y: cy - 20))

    context.saveGState()
    context.addPath(rune)
    context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.98))
    context.setLineWidth(11)
    context.setLineCap(.round)
    context.setLineJoin(.round)
    context.strokePath()
    context.restoreGState()

    // 7. Inner specular border highlight around the squircle
    context.addPath(tilePath)
    context.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.26))
    context.setLineWidth(8)
    context.strokePath()

    context.restoreGState()

    guard let cgImage = context.makeImage() else { return nil }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    rep.size = NSSize(width: pixels, height: pixels)
    return rep.representation(using: .png, properties: [:])
}

for spec in specs {
    guard let pngData = renderIcon(pixels: spec.pixels) else {
        fputs("Error: Failed to render \(spec.filename)\n", stderr)
        exit(1)
    }
    let fileURL = iconsetURL.appendingPathComponent(spec.filename)
    try pngData.write(to: fileURL)
}

// Convert .iconset -> .icns via Apple's iconutil
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconsetURL.path, "-o", outputURL.path]

try process.run()
process.waitUntilExit()

guard process.terminationStatus == 0 else {
    fputs("Error: iconutil exited with status \(process.terminationStatus)\n", stderr)
    exit(process.terminationStatus)
}

try? fileManager.removeItem(at: iconsetURL)
print("Generated macOS AppIcon: \(outputURL.path)")
