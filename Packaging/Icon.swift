// Build-time icon renderer. Run with xcrun swift Packaging/Icon.swift <output>.iconset.
import AppKit

func color(_ rgb: Int, alpha: CGFloat = 1) -> CGColor {
    NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
            green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: alpha).cgColor
}

func gradient(_ colors: [CGColor]) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
               colors: colors as CFArray, locations: nil)!
}

func field() -> CGPath {
    // A continuous rounded square inscribed in the standard macOS icon grid.
    let path = CGMutablePath()
    func axis(_ t: Double) -> CGFloat {
        CGFloat(512 + copysign(412 * pow(abs(t), 0.4), t))
    }
    for i in 0..<512 {
        let angle = Double(i) * .pi / 256
        let point = CGPoint(x: axis(cos(angle)), y: axis(sin(angle)))
        if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
    }
    path.closeSubpath()
    return path
}

func draw(_ context: CGContext, pixels: Int) {
    let scale = CGFloat(pixels) / 1024
    let center = CGPoint(x: 512, y: 512)
    let small = pixels <= 32
    let plate = field()
    context.scaleBy(x: scale, y: scale)

    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -17 * scale),
                      blur: 28 * scale, color: color(0x000815, alpha: 0.42))
    context.setFillColor(color(0x0B182C))
    context.addPath(plate)
    context.fillPath()
    context.restoreGState()

    context.addPath(plate)
    context.clip()
    context.drawLinearGradient(gradient([color(0x071121), color(0x11273E), color(0x233C55)]),
                               start: CGPoint(x: 700, y: 100), end: CGPoint(x: 324, y: 924),
                               options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    context.setLineWidth(5)
    context.setStrokeColor(color(0xBBE8FF, alpha: 0.13))
    context.addPath(plate)
    context.strokePath()

    // The bright voice sits inside a split focus ring. The two muted peaks
    // outside the focus region are omitted at small raster sizes.
    let arc = CGMutablePath()
    let radius: CGFloat = small ? 312 : 303
    let gap: CGFloat = small ? 0.34 : 0.40
    for angle in [CGFloat.zero, CGFloat.pi] {
        arc.move(to: CGPoint(x: center.x + radius * cos(angle + gap),
                             y: center.y + radius * sin(angle + gap)))
        arc.addArc(center: center, radius: radius, startAngle: angle + gap,
                   endAngle: angle + .pi - gap, clockwise: false)
    }
    context.setLineCap(.round)
    context.setLineWidth(small ? 52 : 40)
    context.setStrokeColor(color(0x32C5C3, alpha: 0.87))
    context.addPath(arc)
    context.strokePath()
    if !small {
        context.setStrokeColor(color(0x76B7CF, alpha: 0.49))
        context.setLineWidth(48)
        for x in [CGFloat(202), CGFloat(822)] {
            context.move(to: CGPoint(x: x, y: 477))
            context.addLine(to: CGPoint(x: x, y: 547))
        }
        context.strokePath()
    }

    let width: CGFloat = small ? 66 : 56
    let pitch: CGFloat = small ? 100 : 91
    let heights: [CGFloat] = [133, 304, 433, 239, 112]
    for (i, height) in heights.enumerated() {
        let x = center.x + CGFloat(i - 2) * pitch
        let bar = CGRect(x: x - width / 2, y: center.y - height / 2, width: width, height: height)
        context.addPath(CGPath(roundedRect: bar, cornerWidth: width / 2, cornerHeight: width / 2,
                               transform: nil))
    }
    context.clip()
    context.drawLinearGradient(gradient([color(0x12D5BE), color(0x70F4DD), color(0xD4FFF5)]),
                               start: CGPoint(x: 512, y: 285), end: CGPoint(x: 512, y: 739), options: [])
}

func render(pixels: Int, destination: URL) throws {
    guard let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                       colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let graphics = NSGraphicsContext(bitmapImageRep: image) else {
        throw CocoaError(.fileWriteUnknown)
    }
    let context = graphics.cgContext
    context.clear(CGRect(x: 0, y: 0, width: pixels, height: pixels))
    draw(context, pixels: pixels)
    guard let png = image.representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    try png.write(to: destination, options: .atomic)
}

guard CommandLine.arguments.count == 2 else {
    FileHandle.standardError.write(Data("Usage: swift Icon.swift Nivrelune.iconset\n".utf8))
    exit(64)
}
let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for points in [16, 32, 128, 256, 512] {
    for multiplier in [1, 2] {
        let suffix = multiplier == 2 ? "@2x" : ""
        let name = "icon_\(points)x\(points)\(suffix).png"
        try render(pixels: points * multiplier, destination: folder.appendingPathComponent(name))
    }
}
