// Draws the app icon: swift scripts/icon.swift OUT.iconset
import AppKit

let out = CommandLine.arguments[1]
try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
for (points, scale) in [16, 32, 128, 256, 512].flatMap({ [($0, 1), ($0, 2)] }) {
    let px = points * scale
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    let tile = NSBezierPath(
        roundedRect: NSRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8), xRadius: s * 0.18, yRadius: s * 0.18)
    NSGradient(starting: NSColor(red: 0.16, green: 0.22, blue: 0.36, alpha: 1), ending: NSColor(red: 0.07, green: 0.09, blue: 0.16, alpha: 1))!
        .draw(in: tile, angle: -90)
    func symbol(_ name: String, _ size: CGFloat, _ color: NSColor, _ center: NSPoint) {
        let config = NSImage.SymbolConfiguration(pointSize: s * size, weight: .medium)
            .applying(.init(paletteColors: [color]))
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)!.withSymbolConfiguration(config)!
        image.draw(at: NSPoint(x: s * center.x - image.size.width / 2, y: s * center.y - image.size.height / 2),
            from: .zero, operation: .sourceOver, fraction: 1)
    }
    symbol("tray.fill", 0.36, .white, NSPoint(x: 0.5, y: 0.42))
    symbol("wind", 0.2, NSColor(red: 0.98, green: 0.62, blue: 0.3, alpha: 1), NSPoint(x: 0.5, y: 0.7))
    NSGraphicsContext.restoreGraphicsState()
    let name = "icon_\(points)x\(points)\(scale == 2 ? "@2x" : "").png"
    try rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: "\(out)/\(name)"))
}
