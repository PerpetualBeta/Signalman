// Renders the iconset for AppIcon.icns at the repo root on the Jorvik brand
// plate: run `swift assets/make-icon.swift` from the repo root, then
// `iconutil -c icns assets/AppIcon.iconset -o AppIcon.icns`.
import AppKit

let sizes = [16, 32, 128, 256, 512]
let set = URL(fileURLWithPath: "assets/AppIcon.iconset")
try? FileManager.default.removeItem(at: set)
try FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // Brand plate: full-bleed rounded rect, corner radius s * 0.22, vertical gradient.
    let rect = NSRect(x: 0, y: 0, width: s, height: s)
    let path = NSBezierPath(roundedRect: rect, xRadius: s * 0.22, yRadius: s * 0.22)
    let brandTop = NSColor(srgbRed: 0.05, green: 0.32, blue: 0.58, alpha: 1.0)
    let brandBottom = NSColor(srgbRed: 0.00, green: 0.20, blue: 0.42, alpha: 1.0)
    NSGradient(starting: brandTop, ending: brandBottom)!.draw(in: path, angle: -90)
    // Glyph: a patch cable jack, cool white with a hint of blue so it stays on brand.
    let glyph = NSColor(srgbRed: 0.92, green: 0.95, blue: 1.0, alpha: 1.0)
    let config = NSImage.SymbolConfiguration(pointSize: s * 0.5, weight: .medium)
        .applying(.init(paletteColors: [glyph]))
    if let symbol = NSImage(systemSymbolName: "cable.connector", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
        let sz = symbol.size
        symbol.draw(in: NSRect(x: (s - sz.width) / 2, y: (s - sz.height) / 2, width: sz.width, height: sz.height))
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for size in sizes {
    try render(size).write(to: set.appendingPathComponent("icon_\(size)x\(size).png"))
    try render(size * 2).write(to: set.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
