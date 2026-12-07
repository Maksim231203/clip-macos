import AppKit
import CoreGraphics

let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let iconset = output.appending(path: "AppIcon.iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(red: r, green: g, blue: b, alpha: a)
}

func rounded(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h), cornerWidth: r, cornerHeight: r, transform: nil)
}

func png(size: Int, menu: Bool, url: URL) throws {
    let space = CGColorSpace(name: CGColorSpace.sRGB)!
    let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(size) / 1024
    ctx.scaleBy(x: scale, y: scale)

    if !menu {
        let tile = rounded(87, 87, 850, 850, 193)
        ctx.setShadow(offset: CGSize(width: 0, height: -19), blur: 45, color: color(0.1, 0.02, 0.04, 0.55))
        ctx.addPath(tile)
        ctx.setFillColor(color(0.28, 0.11, 0.16))
        ctx.fillPath()
        ctx.setShadow(offset: .zero, blur: 0)
        ctx.saveGState()
        ctx.addPath(tile)
        ctx.clip()
        let gradient = CGGradient(colorsSpace: space, colors: [color(0.15, 0.07, 0.10), color(0.44, 0.15, 0.24), color(0.24, 0.09, 0.14)] as CFArray,
                                  locations: [0, 0.65, 1])!
        ctx.drawLinearGradient(gradient, start: CGPoint(x: 150, y: 170), end: CGPoint(x: 850, y: 960), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        ctx.setStrokeColor(color(0.96, 0.92, 0.87, 0.18))
        ctx.setLineWidth(4)
        for x in stride(from: 133, to: 321, by: 18) {
            ctx.move(to: CGPoint(x: x, y: 87))
            ctx.addLine(to: CGPoint(x: x, y: 937))
        }
        ctx.strokePath()
        ctx.restoreGState()
        ctx.addPath(rounded(89, 89, 846, 846, 191))
        ctx.setStrokeColor(color(1, 0.87, 0.82, 0.33))
        ctx.setLineWidth(4)
        ctx.strokePath()
    } else {
        ctx.translateBy(x: -310, y: -320)
        ctx.scaleBy(x: 1.61, y: 1.61)
    }

    let ink = menu ? color(0, 0, 0) : color(0.96, 0.92, 0.87)
    let front = rounded(329, 254, 330, 414, 44)
    let back = rounded(401, 326, 330, 414, 44)
    ctx.setStrokeColor(ink)
    ctx.setLineWidth(menu ? 33 : 25)
    ctx.setLineCap(.round)
    ctx.saveGState()
    ctx.addRect(CGRect(x: 0, y: 0, width: 1024, height: 1024))
    ctx.addPath(rounded(314, 239, 360, 444, 56))
    ctx.clip(using: .evenOdd)
    ctx.addPath(back)
    ctx.strokePath()
    ctx.restoreGState()
    ctx.addPath(front)
    ctx.strokePath()
    for (y, end) in [(541, 573), (457, 573), (373, 515)] {
        ctx.move(to: CGPoint(x: 415, y: y))
        ctx.addLine(to: CGPoint(x: end, y: y))
    }
    ctx.strokePath()

    let bitmap = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    if menu { bitmap.size = NSSize(width: 18, height: 18) }
    try bitmap.representation(using: .png, properties: [:])!.write(to: url)
}

for size in [16, 32, 128, 256, 512] {
    try png(size: size, menu: false, url: iconset.appending(path: "icon_\(size)x\(size).png"))
    try png(size: size * 2, menu: false, url: iconset.appending(path: "icon_\(size)x\(size)@2x.png"))
}
try png(size: 18, menu: true, url: output.appending(path: "MenuIcon.png"))
try png(size: 36, menu: true, url: output.appending(path: "MenuIcon@2x.png"))
