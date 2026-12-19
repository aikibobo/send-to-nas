// Draws the app icon and writes a macOS .iconset folder; iconutil turns it into .icns.
//
//   swift gui/make-icon.swift <out.iconset>
//   iconutil -c icns <out.iconset> -o AppIcon.icns
//
// Drawn in code so the repo holds no binary artwork: a blue squircle with a
// white drive and an upward arrow — "send this to the NAS".
import AppKit

func render(px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

    // macOS Big Sur+ grid: 824/1024 body, centred, ~22.5% corner radius
    let inset = s * 100 / 1024
    let body = NSRect(x: inset, y: inset, width: s - 2 * inset, height: s - 2 * inset)
    let shape = NSBezierPath(roundedRect: body, xRadius: body.width * 0.225, yRadius: body.width * 0.225)

    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
    shadow.shadowOffset = NSSize(width: 0, height: -s * 0.01)
    shadow.shadowBlurRadius = s * 0.02
    shadow.set()
    NSColor.black.setFill(); shape.fill()
    NSGraphicsContext.restoreGraphicsState()

    NSGradient(starting: NSColor(srgbRed: 0.27, green: 0.62, blue: 1.0, alpha: 1),
               ending: NSColor(srgbRed: 0.05, green: 0.30, blue: 0.80, alpha: 1))!
        .draw(in: shape, angle: -90)

    let white = NSColor.white
    // drive: a rounded slab in the lower half
    let dw = body.width * 0.62, dh = body.height * 0.22
    let drive = NSRect(x: s / 2 - dw / 2, y: body.minY + body.height * 0.17, width: dw, height: dh)
    let drivePath = NSBezierPath(roundedRect: drive, xRadius: dh * 0.28, yRadius: dh * 0.28)
    white.setFill(); drivePath.fill()
    // two status lights on the drive
    NSColor(srgbRed: 0.05, green: 0.30, blue: 0.80, alpha: 1).setFill()
    let r = dh * 0.11
    for i in 0..<2 {
        let cx = drive.maxX - dh * 0.45 - CGFloat(i) * r * 3.2
        NSBezierPath(ovalIn: NSRect(x: cx - r, y: drive.midY - r, width: 2 * r, height: 2 * r)).fill()
    }

    // arrow pointing up, out of the drive's top towards the NAS
    let aw = body.width * 0.15                       // shaft width
    let headW = body.width * 0.42, headH = body.height * 0.2
    let shaftBottom = drive.maxY + body.height * 0.06
    let headBase = body.minY + body.height * 0.62
    let tip = headBase + headH
    let arrow = NSBezierPath()
    arrow.move(to: NSPoint(x: s / 2 - aw / 2, y: shaftBottom))
    arrow.line(to: NSPoint(x: s / 2 + aw / 2, y: shaftBottom))
    arrow.line(to: NSPoint(x: s / 2 + aw / 2, y: headBase))
    arrow.line(to: NSPoint(x: s / 2 + headW / 2, y: headBase))
    arrow.line(to: NSPoint(x: s / 2, y: tip))
    arrow.line(to: NSPoint(x: s / 2 - headW / 2, y: headBase))
    arrow.line(to: NSPoint(x: s / 2 - aw / 2, y: headBase))
    arrow.close()
    arrow.lineJoinStyle = .round
    white.setFill(); arrow.fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"
try FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try render(px: base).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base).png"))
    try render(px: base * 2).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base)@2x.png"))
}
