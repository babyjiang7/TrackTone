// Generates the 1024×1024 app icon PNG (rounded gradient square + 5 equalizer bars).
// Usage: swift tools/make_icon.swift <out.png>
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/eqdemo-icon-1024.png"
let size = 1024

let colorSpace = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(
    data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
    space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
) else { exit(1) }

// Rounded square background (macOS-style margin)
let margin: CGFloat = 64
let rect = CGRect(x: margin, y: margin, width: CGFloat(size) - 2 * margin, height: CGFloat(size) - 2 * margin)
let corner: CGFloat = 190
ctx.addPath(CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil))
ctx.clip()

let colors = [
    CGColor(red: 0.24, green: 0.33, blue: 0.95, alpha: 1),
    CGColor(red: 0.52, green: 0.20, blue: 0.82, alpha: 1),
] as CFArray
if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0, 1]) {
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 1024), end: CGPoint(x: 512, y: 0), options: [])
}

// Five equalizer bars
let barCount = 5
let barWidth: CGFloat = 78
let gap: CGFloat = 46
let totalWidth = CGFloat(barCount) * barWidth + CGFloat(barCount - 1) * gap
let startX = (CGFloat(size) - totalWidth) / 2
let heights: [CGFloat] = [300, 470, 640, 430, 250]
let baseY: CGFloat = 230
ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 0.96)
for i in 0..<barCount {
    let x = startX + CGFloat(i) * (barWidth + gap)
    let barRect = CGRect(x: x, y: baseY, width: barWidth, height: heights[i])
    ctx.addPath(CGPath(roundedRect: barRect, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2, transform: nil))
    ctx.fillPath()
}

guard let image = ctx.makeImage() else { exit(2) }
let url = URL(fileURLWithPath: outPath) as CFURL
guard let dest = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil) else { exit(3) }
CGImageDestinationAddImage(dest, image, nil)
guard CGImageDestinationFinalize(dest) else { exit(4) }
print("wrote \(outPath)")
