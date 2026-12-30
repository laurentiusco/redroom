// Renders the 1024px app icon: swift Support/make-icon.swift out.png
import AppKit

let px = 1024
let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
            blue: CGFloat(hex & 0xff) / 255, alpha: a)
}
func gradient(_ colors: [CGColor]) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: nil)!
}

// Tile (macOS icon grid: 824px body, centered)
let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
let tilePath = CGPath(roundedRect: tile, cornerWidth: 186, cornerHeight: 186, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: rgb(0, 0.4))
ctx.addPath(tilePath); ctx.setFillColor(rgb(0x16171B)); ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(tilePath); ctx.clip()
ctx.drawLinearGradient(gradient([rgb(0x34373F), rgb(0x141519)]),
                       start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
ctx.restoreGState()

// Photo card
let card = CGRect(x: 214, y: 268, width: 596, height: 488)
let cardPath = CGPath(roundedRect: card, cornerWidth: 54, cornerHeight: 54, transform: nil)
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: rgb(0, 0.5))
ctx.addPath(cardPath); ctx.setFillColor(rgb(0xFFFFFF)); ctx.fillPath()
ctx.restoreGState()
ctx.saveGState()
ctx.addPath(cardPath); ctx.clip()
ctx.drawLinearGradient(gradient([rgb(0xFFC46B), rgb(0xF2766B), rgb(0x8F4B8C)]),
                       start: CGPoint(x: 512, y: card.maxY), end: CGPoint(x: 512, y: card.minY), options: [])
// Sun
ctx.setFillColor(rgb(0xFFF1C9))
ctx.fillEllipse(in: CGRect(x: 600, y: 560, width: 120, height: 120))
// Ridges
ctx.setFillColor(rgb(0x5B2F63, 0.85))
ctx.move(to: CGPoint(x: card.minX, y: 400))
ctx.addLine(to: CGPoint(x: 360, y: 560)); ctx.addLine(to: CGPoint(x: 470, y: 470))
ctx.addLine(to: CGPoint(x: 560, y: 540)); ctx.addLine(to: CGPoint(x: card.maxX, y: 380))
ctx.addLine(to: CGPoint(x: card.maxX, y: card.minY)); ctx.addLine(to: CGPoint(x: card.minX, y: card.minY))
ctx.fillPath()
ctx.setFillColor(rgb(0x271A33))
ctx.move(to: CGPoint(x: card.minX, y: 330))
ctx.addLine(to: CGPoint(x: 430, y: 440)); ctx.addLine(to: CGPoint(x: 640, y: 330))
ctx.addLine(to: CGPoint(x: card.maxX, y: 420)); ctx.addLine(to: CGPoint(x: card.maxX, y: card.minY))
ctx.addLine(to: CGPoint(x: card.minX, y: card.minY))
ctx.fillPath()
ctx.restoreGState()
// Card edge
ctx.addPath(cardPath); ctx.setStrokeColor(rgb(0xFFFFFF, 0.9)); ctx.setLineWidth(12); ctx.strokePath()

let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
