// Renders Isotope's app icon from the approved brand artwork, with no deps.
//
// `Scripts/icon/isotope.svg` is the exact approved icon (sahilsaleem.com,
// public/icons/apps/isotope.svg): a black tile, white cycle glyph, lime centre
// and the small S. It is not redrawn or recoloured here. This script only
// places it on the macOS icon grid (art at ~82% of the canvas) and writes
// every size an .iconset needs.
//
//   swift Scripts/make-app-icon.swift /tmp/Isotope.iconset
//   iconutil -c icns /tmp/Isotope.iconset -o Isotope/Resources/AppIcon.icns
//
// The checked-in .icns is the build product of exactly those two commands.
import AppKit
import Foundation

let outDir = CommandLine.arguments.count > 1
    ? URL(fileURLWithPath: CommandLine.arguments[1])
    : URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let scriptDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let svgURL = scriptDir.appendingPathComponent("icon/isotope.svg")
guard let artwork = NSImage(contentsOf: svgURL) else {
    fatalError("Cannot read \(svgURL.path)")
}

func render(pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSGraphicsContext.current?.imageInterpolation = .high
    let s = CGFloat(pixels)
    // macOS icon grid: the tile occupies ~82% of the canvas, with a soft
    // shadow below it like every other Mac app icon.
    let inset = s * 0.09
    let plate = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
    shadow.shadowOffset = NSSize(width: 0, height: -s * 0.01)
    shadow.shadowBlurRadius = s * 0.02
    shadow.set()
    artwork.draw(in: plate, from: .zero, operation: .sourceOver, fraction: 1)
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let sizes: [(name: String, pixels: Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for size in sizes {
    try! render(pixels: size.pixels).write(to: outDir.appendingPathComponent("\(size.name).png"))
}
print("Wrote \(sizes.count) images to \(outDir.path)")
