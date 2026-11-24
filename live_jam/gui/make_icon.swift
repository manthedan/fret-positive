import AppKit
import CoreGraphics
import Foundation

// MARK: - LiveJam app icon generator
//
// Draws the icon procedurally (no binary assets in the repo): a sunburst acoustic top, its soundhole
// glowing with the app's four-beat ring, six strings across it. `build_app.sh` compiles and runs this
// to produce `AppIcon.iconset`, then `iconutil` turns it into `AppIcon.icns`.
//
// Usage: make_icon <output.iconset directory>

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, components: [r, g, b, a])!
}

func gradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
               colors: stops.map { $0.1 } as CFArray,
               locations: stops.map { $0.0 })!
}

func arcPath(center: CGPoint, radius: CGFloat, fromTurn a0: CGFloat, toTurn a1: CGFloat) -> CGPath {
    // Turns are measured clockwise from 12 o'clock, like the in-app beat ring.
    let path = CGMutablePath()
    let start = CGFloat.pi / 2 - a0 * 2 * .pi
    let end = CGFloat.pi / 2 - a1 * 2 * .pi
    path.addArc(center: center, radius: radius, startAngle: start, endAngle: end, clockwise: true)
    return path
}

func drawIcon(into ctx: CGContext, canvas s: CGFloat) {
    let unit = s / 1024.0
    ctx.scaleBy(x: unit, y: unit)

    let plate = CGRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = CGPath(roundedRect: plate, cornerWidth: 186, cornerHeight: 186, transform: nil)
    let center = CGPoint(x: 512, y: 512)

    // Soft drop shadow under the plate
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0, 0, 0, 0.38))
    ctx.addPath(squircle)
    ctx.setFillColor(color(0.30, 0.12, 0.08))
    ctx.fillPath()
    ctx.restoreGState()

    // Sunburst spruce top
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()
    ctx.drawRadialGradient(
        gradient([
            (0.00, color(1.00, 0.84, 0.50)),
            (0.42, color(0.98, 0.66, 0.30)),
            (0.74, color(0.78, 0.33, 0.17)),
            (1.00, color(0.32, 0.11, 0.09)),
        ]),
        startCenter: CGPoint(x: 512, y: 540), startRadius: 0,
        endCenter: CGPoint(x: 512, y: 512), endRadius: 600,
        options: [.drawsAfterEndLocation])

    // Fine wood grain
    for i in 0..<46 {
        let x = 100 + CGFloat(i) * 18.2 + (i % 3 == 0 ? 4 : 0)
        ctx.setStrokeColor(color(0.35, 0.14, 0.06, i % 2 == 0 ? 0.055 : 0.03))
        ctx.setLineWidth(i % 4 == 0 ? 3 : 1.6)
        ctx.move(to: CGPoint(x: x, y: 100))
        ctx.addCurve(to: CGPoint(x: x + 6, y: 924),
                     control1: CGPoint(x: x + 10, y: 380), control2: CGPoint(x: x - 8, y: 660))
        ctx.strokePath()
    }

    // Top sheen
    ctx.drawLinearGradient(
        gradient([(0.0, color(1, 1, 1, 0.22)), (0.45, color(1, 1, 1, 0.0))]),
        start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 420), options: [])
    ctx.restoreGState()

    // Rosette
    let rosette: [(CGFloat, CGFloat, CGColor)] = [
        (300, 10, color(0.24, 0.09, 0.06, 0.92)),
        (282, 7, color(1.00, 0.93, 0.76, 0.95)),
        (268, 12, color(0.24, 0.09, 0.06, 0.92)),
        (252, 5, color(1.00, 0.93, 0.76, 0.85)),
    ]
    for (r, w, c) in rosette {
        ctx.setStrokeColor(c)
        ctx.setLineWidth(w)
        ctx.strokeEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
    }

    // Soundhole
    let holeR: CGFloat = 238
    let hole = CGRect(x: center.x - holeR, y: center.y - holeR, width: holeR * 2, height: holeR * 2)
    ctx.saveGState()
    ctx.addEllipse(in: hole)
    ctx.clip()
    ctx.drawRadialGradient(
        gradient([(0.0, color(0.17, 0.08, 0.06)), (0.72, color(0.07, 0.035, 0.035)), (1.0, color(0.02, 0.01, 0.01))]),
        startCenter: CGPoint(x: 512, y: 470), startRadius: 0,
        endCenter: center, endRadius: holeR, options: [.drawsAfterEndLocation])
    // Warm glow rising from inside the body
    ctx.drawRadialGradient(
        gradient([(0.0, color(1.0, 0.72, 0.32, 0.55)), (1.0, color(1.0, 0.60, 0.25, 0.0))]),
        startCenter: center, startRadius: 0, endCenter: center, endRadius: 200, options: [])
    ctx.restoreGState()

    // The four-beat ring (three beats played, playhead entering the fourth)
    let ringR: CGFloat = 150
    let gap: CGFloat = 0.022
    ctx.setLineCap(.round)
    for beat in 0..<4 {
        let a0 = CGFloat(beat) / 4 + gap
        let a1 = CGFloat(beat + 1) / 4 - gap
        ctx.setLineWidth(34)
        ctx.setStrokeColor(color(1.0, 0.95, 0.82, 0.16))
        ctx.addPath(arcPath(center: center, radius: ringR, fromTurn: a0, toTurn: a1))
        ctx.strokePath()
        let litEnd: CGFloat = beat < 3 ? a1 : a0 + 0.045
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 26, color: color(1.0, 0.70, 0.28, 0.95))
        ctx.setStrokeColor(color(1.0, 0.86, 0.52))
        ctx.addPath(arcPath(center: center, radius: ringR, fromTurn: a0, toTurn: litEnd))
        ctx.strokePath()
        ctx.restoreGState()
    }
    // Playhead
    let headTurn: CGFloat = 0.75 + gap + 0.045
    let headAngle = CGFloat.pi / 2 - headTurn * 2 * .pi
    let head = CGPoint(x: center.x + ringR * cos(headAngle), y: center.y + ringR * sin(headAngle))
    ctx.saveGState()
    ctx.setShadow(offset: .zero, blur: 30, color: color(1.0, 0.85, 0.5, 1.0))
    ctx.setFillColor(color(1, 1, 1))
    ctx.fillEllipse(in: CGRect(x: head.x - 21, y: head.y - 21, width: 42, height: 42))
    ctx.restoreGState()

    // Six strings (bass on the left, a touch thicker), clipped to the plate
    ctx.saveGState()
    ctx.addPath(squircle)
    ctx.clip()
    let widths: [CGFloat] = [9.5, 8.2, 7.0, 5.6, 4.6, 3.8]
    for i in 0..<6 {
        let x = 512 + (CGFloat(i) - 2.5) * 62
        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 7, height: -5), blur: 9, color: color(0, 0, 0, 0.42))
        ctx.setLineCap(.butt)
        ctx.setLineWidth(widths[i])
        ctx.setStrokeColor(i < 3 ? color(0.93, 0.80, 0.56) : color(0.96, 0.95, 0.93))
        ctx.move(to: CGPoint(x: x, y: 90))
        ctx.addLine(to: CGPoint(x: x, y: 934))
        ctx.strokePath()
        ctx.restoreGState()
        // Specular edge
        ctx.setLineWidth(max(1.2, widths[i] * 0.28))
        ctx.setStrokeColor(color(1, 1, 1, 0.55))
        ctx.move(to: CGPoint(x: x - widths[i] * 0.22, y: 90))
        ctx.addLine(to: CGPoint(x: x - widths[i] * 0.22, y: 934))
        ctx.strokePath()
    }
    ctx.restoreGState()

    // Hairline rim so the plate reads on any wallpaper
    ctx.addPath(squircle)
    ctx.setStrokeColor(color(1, 1, 1, 0.16))
    ctx.setLineWidth(3)
    ctx.strokePath()
}

func renderPNG(pixels: Int) -> Data? {
    guard let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
    ctx.interpolationQuality = .high
    ctx.setShouldAntialias(true)
    drawIcon(into: ctx, canvas: CGFloat(pixels))
    guard let image = ctx.makeImage() else { return nil }
    return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
}

let args = CommandLine.arguments
guard args.count >= 2 else {
    FileHandle.standardError.write(Data("usage: make_icon <output.iconset>\n".utf8))
    exit(2)
}
let outDir = URL(fileURLWithPath: args[1], isDirectory: true)
do {
    try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
    let variants: [(String, Int)] = [
        ("icon_16x16", 16), ("icon_16x16@2x", 32), ("icon_32x32", 32), ("icon_32x32@2x", 64),
        ("icon_128x128", 128), ("icon_128x128@2x", 256), ("icon_256x256", 256), ("icon_256x256@2x", 512),
        ("icon_512x512", 512), ("icon_512x512@2x", 1024),
    ]
    for (name, px) in variants {
        guard let data = renderPNG(pixels: px) else {
            FileHandle.standardError.write(Data("could not render \(name)\n".utf8))
            exit(1)
        }
        try data.write(to: outDir.appendingPathComponent("\(name).png"))
    }
} catch {
    FileHandle.standardError.write(Data("icon generation failed: \(error.localizedDescription)\n".utf8))
    exit(1)
}
