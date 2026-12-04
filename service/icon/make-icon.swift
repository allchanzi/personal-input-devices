// Renders the PersonalInputService icon: a keycap with an analog-signal wave on a navy squircle.
//   swift make-icon.swift <out-dir>   → icon_1024.png + PersonalInputService.iconset/
import AppKit
import CoreGraphics

func render(_ px: Int) -> CGImage {
    let s = CGFloat(px)
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.scaleBy(x: s / 1024, y: s / 1024)
    let rgb = { (r: CGFloat, g: CGFloat, b: CGFloat, a: CGFloat) in CGColor(srgbRed: r / 255, green: g / 255, blue: b / 255, alpha: a) }
    let space = CGColorSpace(name: CGColorSpace.sRGB)!

    // Squircle background (macOS icon grid: 824 pt body inside 1024, radius ≈ 185).
    let body = CGRect(x: 100, y: 100, width: 824, height: 824)
    let bg = CGPath(roundedRect: body, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: rgb(0, 0, 0, 0.35))
    ctx.addPath(bg); ctx.setFillColor(rgb(20, 26, 44, 1)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(bg); ctx.clip()
    ctx.drawLinearGradient(CGGradient(colorsSpace: space, colors: [rgb(38, 52, 92, 1), rgb(14, 18, 34, 1)] as CFArray, locations: [0, 1])!,
                           start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    // Soft glow behind the key.
    ctx.drawRadialGradient(CGGradient(colorsSpace: space, colors: [rgb(91, 157, 255, 0.35), rgb(91, 157, 255, 0)] as CFArray, locations: [0, 1])!,
                           startCenter: CGPoint(x: 512, y: 470), startRadius: 0, endCenter: CGPoint(x: 512, y: 470), endRadius: 420, options: [])
    ctx.restoreGState()

    // Keycap: skirt (darker) and top face (lighter), slightly raised.
    let skirt = CGRect(x: 262, y: 250, width: 500, height: 500)
    let skirtPath = CGPath(roundedRect: skirt, cornerWidth: 96, cornerHeight: 96, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 40, color: rgb(0, 0, 0, 0.5))
    ctx.addPath(skirtPath); ctx.setFillColor(rgb(30, 76, 170, 1)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(skirtPath); ctx.clip()
    ctx.drawLinearGradient(CGGradient(colorsSpace: space, colors: [rgb(47, 111, 224, 1), rgb(24, 60, 140, 1)] as CFArray, locations: [0, 1])!,
                           start: CGPoint(x: 512, y: 750), end: CGPoint(x: 512, y: 250), options: [])
    ctx.restoreGState()

    let top = CGRect(x: 312, y: 330, width: 400, height: 380)
    let topPath = CGPath(roundedRect: top, cornerWidth: 70, cornerHeight: 70, transform: nil)
    ctx.saveGState()
    ctx.addPath(topPath); ctx.clip()
    ctx.drawLinearGradient(CGGradient(colorsSpace: space, colors: [rgb(140, 190, 255, 1), rgb(91, 157, 255, 1)] as CFArray, locations: [0, 1])!,
                           start: CGPoint(x: 512, y: 710), end: CGPoint(x: 512, y: 330), options: [])
    ctx.restoreGState()
    ctx.addPath(topPath); ctx.setStrokeColor(rgb(255, 255, 255, 0.35)); ctx.setLineWidth(4); ctx.strokePath()

    // Analog signal: a wave that ramps up, like a key being pressed deeper.
    let wave = CGMutablePath()
    let x0: CGFloat = 352, x1: CGFloat = 672, mid: CGFloat = 520
    wave.move(to: CGPoint(x: x0, y: mid))
    for i in 0...160 {
        let t = CGFloat(i) / 160
        let x = x0 + (x1 - x0) * t
        let amp = 22 + 70 * t
        let y = mid + sin(t * .pi * 4.5) * amp
        wave.addLine(to: CGPoint(x: x, y: y))
    }
    ctx.addPath(wave)
    ctx.setLineCap(.round); ctx.setLineJoin(.round)
    ctx.setStrokeColor(rgb(255, 255, 255, 1)); ctx.setLineWidth(30); ctx.strokePath()

    return ctx.makeImage()!
}

func png(_ img: CGImage, _ url: URL) {
    let rep = NSBitmapImageRep(cgImage: img)
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
}

let out = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? ".")
let set = out.appendingPathComponent("PersonalInputService.iconset")
try? FileManager.default.createDirectory(at: set, withIntermediateDirectories: true)
png(render(1024), out.appendingPathComponent("icon_1024.png"))
for base in [16, 32, 128, 256, 512] {
    png(render(base), set.appendingPathComponent("icon_\(base)x\(base).png"))
    png(render(base * 2), set.appendingPathComponent("icon_\(base)x\(base)@2x.png"))
}
print("ok")
