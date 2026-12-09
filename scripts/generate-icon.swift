import AppKit
import Foundation

guard CommandLine.arguments.count == 2 else {
    fputs("Usage: generate-icon.swift <output-AppIcon.icns>\n", stderr)
    exit(1)
}

let outputURL = URL(fileURLWithPath: CommandLine.arguments[1])
try FileManager.default.createDirectory(
    at: outputURL.deletingLastPathComponent(),
    withIntermediateDirectories: true
)

// Standard Apple ICNS PNG-backed OSType chunks
let specs: [(chunkType: String, pixels: Int)] = [
    ("icp4", 16),   // 16x16
    ("ic11", 32),   // 16x16@2x
    ("icp5", 32),   // 32x32
    ("ic12", 64),   // 32x32@2x
    ("ic07", 128),  // 128x128
    ("ic13", 256),  // 128x128@2x
    ("ic08", 256),  // 256x256
    ("ic14", 512),  // 256x256@2x
    ("ic09", 512),  // 512x512
    ("ic10", 1024)  // 512x512@2x
]

func renderIconPNG(size: Int) -> Data? {
    let s = CGFloat(size)
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: size,
        pixelsHigh: size,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .calibratedRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        return nil
    }
    rep.size = NSSize(width: s, height: s)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    // macOS rounded-square icon backdrop with deep slate-indigo gradient
    let inset = s * 0.08
    let rect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let corner = s * 0.22
    let bgPath = NSBezierPath(roundedRect: rect, xRadius: corner, yRadius: corner)
    let gradient = NSGradient(colors: [
        NSColor(calibratedRed: 0.14, green: 0.20, blue: 0.34, alpha: 1.0),
        NSColor(calibratedRed: 0.07, green: 0.10, blue: 0.18, alpha: 1.0)
    ])
    gradient?.draw(in: bgPath, angle: -90)

    NSColor.white.withAlphaComponent(0.16).setStroke()
    bgPath.lineWidth = max(1, s * 0.014)
    bgPath.stroke()

    // Centered internal drive SF Symbol
    let symbolSize = s * 0.46
    let cfg = NSImage.SymbolConfiguration(pointSize: symbolSize, weight: .semibold)
        .applying(.init(paletteColors: [NSColor.white]))
    if let drive = NSImage(systemSymbolName: "internaldrive.fill", accessibilityDescription: nil)?
        .withSymbolConfiguration(cfg)
    {
        let drawSize = drive.size
        let targetW = min(s * 0.56, drawSize.width)
        let aspect = drawSize.height / max(1, drawSize.width)
        let targetH = targetW * aspect
        let drawRect = NSRect(
            x: (s - targetW) / 2,
            y: (s - targetH) / 2,
            width: targetW,
            height: targetH
        )
        drive.draw(in: drawRect)
    }

    // Orange pulse indicator dot
    let dotDiameter = s * 0.16
    let dotRect = NSRect(
        x: rect.maxX - dotDiameter - s * 0.08,
        y: rect.maxY - dotDiameter - s * 0.08,
        width: dotDiameter,
        height: dotDiameter
    )
    NSColor(calibratedRed: 1.0, green: 0.58, blue: 0.10, alpha: 1.0).setFill()
    NSBezierPath(ovalIn: dotRect).fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])
}

func appendUInt32BE(_ value: UInt32, to data: inout Data) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

var body = Data()
var cachedPNGs: [Int: Data] = [:]

for spec in specs {
    let png = cachedPNGs[spec.pixels] ?? renderIconPNG(size: spec.pixels)
    if let png {
        cachedPNGs[spec.pixels] = png
        body.append(contentsOf: spec.chunkType.utf8)
        appendUInt32BE(UInt32(8 + png.count), to: &body)
        body.append(png)
    }
}

var icns = Data()
icns.append(contentsOf: "icns".utf8)
appendUInt32BE(UInt32(8 + body.count), to: &icns)
icns.append(body)

try icns.write(to: outputURL)
