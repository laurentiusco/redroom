// Renders the app icon as a compressed PNG or multi-resolution .icns:
//   swift Support/make-icon.swift out.png [size]
//   swift Support/make-icon.swift Support/AppIcon.icns
import AppKit
import Foundation

func renderIcon(px: Int) -> CGImage {
    let ctx = CGContext(data: nil, width: px, height: px, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let s = CGFloat(px) / 1024.0
    ctx.scaleBy(x: s, y: s)

    func rgb(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat((hex >> 16) & 0xff) / 255,
                green: CGFloat((hex >> 8) & 0xff) / 255,
                blue: CGFloat(hex & 0xff) / 255, alpha: a)
    }

    // Exact per-row vertical interpolation avoids CoreGraphics's spatial gradient
    // noise so PNG compression stays tight without losing visual smoothness.
    func drawVerticalGradient(rect: CGRect, stops: [(CGFloat, UInt32)]) {
        let yMin = Int(floor(rect.minY * s)), yMax = Int(ceil(rect.maxY * s))
        for py in yMin..<yMax {
            let y = (CGFloat(py) + 0.5) / s
            let t = max(0, min(1, (rect.maxY - y) / rect.height))
            var c0 = stops[0], c1 = stops[stops.count - 1]
            for i in 0..<(stops.count - 1) {
                if t >= stops[i].0 && t <= stops[i + 1].0 { c0 = stops[i]; c1 = stops[i + 1]; break }
            }
            let u = c1.0 > c0.0 ? (t - c0.0) / (c1.0 - c0.0) : 0
            func ch(_ h: UInt32, _ shift: Int) -> CGFloat { CGFloat((h >> shift) & 0xff) / 255.0 }
            ctx.setFillColor(CGColor(
                srgbRed: ch(c0.1, 16) * (1 - u) + ch(c1.1, 16) * u,
                green: ch(c0.1, 8) * (1 - u) + ch(c1.1, 8) * u,
                blue: ch(c0.1, 0) * (1 - u) + ch(c1.1, 0) * u,
                alpha: 1))
            ctx.fill(CGRect(x: rect.minX, y: CGFloat(py) / s, width: rect.width, height: 1.0 / s + 0.01))
        }
    }

    // Tile (macOS icon grid: 824px body, centered) — deep darkroom obsidian with subtle crimson warmth
    let tile = CGRect(x: 100, y: 100, width: 824, height: 824)
    let tilePath = CGPath(roundedRect: tile, cornerWidth: 186, cornerHeight: 186, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -14), blur: 30, color: rgb(0, 0.45))
    ctx.addPath(tilePath); ctx.setFillColor(rgb(0x161013)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(tilePath); ctx.clip()
    drawVerticalGradient(rect: tile, stops: [(0, 0x301E24), (0.55, 0x1D1317), (1, 0x110B0E)])
    ctx.restoreGState()

    // Photo card — darkroom safelight crimson sky over deep silhouetted peaks
    let card = CGRect(x: 214, y: 268, width: 596, height: 488)
    let cardPath = CGPath(roundedRect: card, cornerWidth: 54, cornerHeight: 54, transform: nil)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10), blur: 26, color: rgb(0, 0.55))
    ctx.addPath(cardPath); ctx.setFillColor(rgb(0xFFFFFF)); ctx.fillPath()
    ctx.restoreGState()
    ctx.saveGState()
    ctx.addPath(cardPath); ctx.clip()
    drawVerticalGradient(rect: card, stops: [(0, 0xFF6B6B), (0.45, 0xD62839), (1, 0x6A1228)])
    ctx.setFillColor(rgb(0xFFE8E6))
    ctx.fillEllipse(in: CGRect(x: 600, y: 560, width: 120, height: 120))
    ctx.setFillColor(rgb(0x470E1E, 0.88))
    ctx.move(to: CGPoint(x: card.minX, y: 400))
    ctx.addLine(to: CGPoint(x: 360, y: 560)); ctx.addLine(to: CGPoint(x: 470, y: 470))
    ctx.addLine(to: CGPoint(x: 560, y: 540)); ctx.addLine(to: CGPoint(x: card.maxX, y: 380))
    ctx.addLine(to: CGPoint(x: card.maxX, y: card.minY)); ctx.addLine(to: CGPoint(x: card.minX, y: card.minY))
    ctx.fillPath()
    ctx.setFillColor(rgb(0x1E0810))
    ctx.move(to: CGPoint(x: card.minX, y: 330))
    ctx.addLine(to: CGPoint(x: 430, y: 440)); ctx.addLine(to: CGPoint(x: 640, y: 330))
    ctx.addLine(to: CGPoint(x: card.maxX, y: 420)); ctx.addLine(to: CGPoint(x: card.maxX, y: card.minY))
    ctx.addLine(to: CGPoint(x: card.minX, y: card.minY))
    ctx.fillPath()
    ctx.restoreGState()
    ctx.addPath(cardPath); ctx.setStrokeColor(rgb(0xFFF5F5, 0.92)); ctx.setLineWidth(12); ctx.strokePath()
    return ctx.makeImage()!
}

struct RGBA: Hashable { var r, g, b, a: UInt8 }

// Quantizes to an 8-bit indexed RGBA PNG (PLTE + full 8-bit tRNS alpha) via
// variance-minimizing splits and K-means refinement in premultiplied RGBA space.
func encodeIndexedPNG(cg: CGImage, maxColors: Int = 256) -> Data {
    let w = cg.width, h = cg.height
    var raw = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &raw, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))

    var pixels = [RGBA](repeating: RGBA(r: 0, g: 0, b: 0, a: 0), count: w * h)
    var hist: [RGBA: Int] = [:]
    for i in 0..<(w * h) {
        let a = raw[i * 4 + 3]
        let p: RGBA
        if a == 0 {
            p = RGBA(r: 0, g: 0, b: 0, a: 0)
        } else if a == 255 {
            p = RGBA(r: raw[i * 4], g: raw[i * 4 + 1], b: raw[i * 4 + 2], a: 255)
        } else {
            let af = 255.0 / Double(a)
            p = RGBA(
                r: UInt8(min(255, Int(round(Double(raw[i * 4]) * af)))),
                g: UInt8(min(255, Int(round(Double(raw[i * 4 + 1]) * af)))),
                b: UInt8(min(255, Int(round(Double(raw[i * 4 + 2]) * af)))),
                a: a)
        }
        pixels[i] = p
        hist[p, default: 0] += 1
    }

    struct Entry { var p: RGBA; var w: Double; var c0, c1, c2, c3: Double }
    let items = hist.map { (k, cnt) -> Entry in
        let a = Double(k.a) / 255.0
        return Entry(p: k, w: Double(cnt), c0: Double(k.r) * a, c1: Double(k.g) * a,
                     c2: Double(k.b) * a, c3: Double(k.a) * 1.5)
    }

    struct Cluster {
        var es: [Entry]
        var sse: Double
        var axis: Int
        var mean: (Double, Double, Double, Double)
        init(_ es: [Entry]) {
            self.es = es
            var sw = 0.0, s0 = 0.0, s1 = 0.0, s2 = 0.0, s3 = 0.0
            for e in es { sw += e.w; s0 += e.c0 * e.w; s1 += e.c1 * e.w; s2 += e.c2 * e.w; s3 += e.c3 * e.w }
            let m0 = s0 / sw, m1 = s1 / sw, m2 = s2 / sw, m3 = s3 / sw
            mean = (m0, m1, m2, m3)
            var v0 = 0.0, v1 = 0.0, v2 = 0.0, v3 = 0.0
            for e in es {
                let d0 = e.c0 - m0, d1 = e.c1 - m1, d2 = e.c2 - m2, d3 = e.c3 - m3
                v0 += d0 * d0 * e.w; v1 += d1 * d1 * e.w; v2 += d2 * d2 * e.w; v3 += d3 * d3 * e.w
            }
            sse = v0 + v1 + v2 + v3
            let mv = max(v0, max(v1, max(v2, v3)))
            axis = (mv == v0) ? 0 : (mv == v1 ? 1 : (mv == v2 ? 2 : 3))
        }
    }

    var clusters = [Cluster(items)]
    while clusters.count < maxColors {
        var best = -1, bestSSE = 0.0
        for i in 0..<clusters.count where clusters[i].es.count > 1 && clusters[i].sse > bestSSE {
            bestSSE = clusters[i].sse; best = i
        }
        if best < 0 { break }
        let cl = clusters.remove(at: best)
        let ax = cl.axis
        let cut = ax == 0 ? cl.mean.0 : (ax == 1 ? cl.mean.1 : (ax == 2 ? cl.mean.2 : cl.mean.3))
        var left: [Entry] = [], right: [Entry] = []
        for e in cl.es {
            let v = ax == 0 ? e.c0 : (ax == 1 ? e.c1 : (ax == 2 ? e.c2 : e.c3))
            if v <= cut { left.append(e) } else { right.append(e) }
        }
        if left.isEmpty || right.isEmpty {
            let sorted = cl.es.sorted { x, y in
                let vx = ax == 0 ? x.c0 : (ax == 1 ? x.c1 : (ax == 2 ? x.c2 : x.c3))
                let vy = ax == 0 ? y.c0 : (ax == 1 ? y.c1 : (ax == 2 ? y.c2 : y.c3))
                return vx < vy
            }
            let mid = sorted.count / 2
            left = Array(sorted[0..<mid]); right = Array(sorted[mid..<sorted.count])
        }
        clusters.append(Cluster(left))
        clusters.append(Cluster(right))
    }

    var centers = clusters.map { $0.mean }
    for _ in 0..<10 {
        var sw = [Double](repeating: 0, count: centers.count)
        var s0 = sw, s1 = sw, s2 = sw, s3 = sw
        for e in items {
            var best = 0, bestD = Double.infinity
            for j in 0..<centers.count {
                let c = centers[j]
                let d0 = e.c0 - c.0, d1 = e.c1 - c.1, d2 = e.c2 - c.2, d3 = e.c3 - c.3
                let d = d0 * d0 + d1 * d1 + d2 * d2 + d3 * d3
                if d < bestD { bestD = d; best = j }
            }
            sw[best] += e.w; s0[best] += e.c0 * e.w; s1[best] += e.c1 * e.w; s2[best] += e.c2 * e.w; s3[best] += e.c3 * e.w
        }
        for j in 0..<centers.count where sw[j] > 0 {
            centers[j] = (s0[j] / sw[j], s1[j] / sw[j], s2[j] / sw[j], s3[j] / sw[j])
        }
    }

    var palette = Array(Set(centers.map { c -> RGBA in
        let a = UInt8(min(255, max(0, Int(round(c.3 / 1.5)))))
        if a == 0 { return RGBA(r: 0, g: 0, b: 0, a: 0) }
        let af = 255.0 / Double(a)
        return RGBA(
            r: UInt8(min(255, max(0, Int(round(c.0 * af))))),
            g: UInt8(min(255, max(0, Int(round(c.1 * af))))),
            b: UInt8(min(255, max(0, Int(round(c.2 * af))))),
            a: a)
    }))
    palette.sort { ($0.a, $0.r, $0.g, $0.b) < ($1.a, $1.r, $1.g, $1.b) }

    let palC = palette.map { p -> (Double, Double, Double, Double) in
        let a = Double(p.a) / 255.0
        return (Double(p.r) * a, Double(p.g) * a, Double(p.b) * a, Double(p.a) * 1.5)
    }
    var map: [RGBA: UInt8] = [:]
    for e in items {
        var best = 0, bestD = Double.infinity
        for j in 0..<palC.count {
            let c = palC[j]
            let d0 = e.c0 - c.0, d1 = e.c1 - c.1, d2 = e.c2 - c.2, d3 = e.c3 - c.3
            let d = d0 * d0 + d1 * d1 + d2 * d2 + d3 * d3
            if d < bestD { bestD = d; best = j }
        }
        map[e.p] = UInt8(best)
    }

    func crc32(_ data: [UInt8]) -> UInt32 {
        var c: UInt32 = 0xffffffff
        for byte in data {
            c ^= UInt32(byte)
            for _ in 0..<8 { c = (c & 1) != 0 ? (0xedb88320 ^ (c >> 1)) : (c >> 1) }
        }
        return c ^ 0xffffffff
    }
    func chunk(_ type: String, _ payload: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        withUnsafeBytes(of: UInt32(payload.count).bigEndian) { out.append(contentsOf: $0) }
        let tb = Array(type.utf8)
        out.append(contentsOf: tb); out.append(contentsOf: payload)
        withUnsafeBytes(of: crc32(tb + payload).bigEndian) { out.append(contentsOf: $0) }
        return out
    }

    var ihdr: [UInt8] = []
    withUnsafeBytes(of: UInt32(w).bigEndian) { ihdr.append(contentsOf: $0) }
    withUnsafeBytes(of: UInt32(h).bigEndian) { ihdr.append(contentsOf: $0) }
    ihdr.append(contentsOf: [8, 3, 0, 0, 0])
    var plte: [UInt8] = []
    for p in palette { plte.append(contentsOf: [p.r, p.g, p.b]) }
    var trns = palette.map { $0.a }
    while let last = trns.last, last == 255 { trns.removeLast() }

    var scanlines = [UInt8](repeating: 0, count: h * (1 + w))
    for y in 0..<h {
        scanlines[y * (1 + w)] = 0
        for x in 0..<w { scanlines[y * (1 + w) + 1 + x] = map[pixels[y * w + x]]! }
    }
    let compressed = try! (Data(scanlines) as NSData).compressed(using: .zlib) as Data
    var s1: UInt32 = 1, s2: UInt32 = 0
    for b in scanlines { s1 = (s1 + UInt32(b)) % 65521; s2 = (s2 + s1) % 65521 }
    let adler = ((s2 << 16) | s1).bigEndian
    var idat: [UInt8] = [0x78, 0x9C]
    idat.append(contentsOf: compressed)
    withUnsafeBytes(of: adler) { idat.append(contentsOf: $0) }

    var png: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    png.append(contentsOf: chunk("IHDR", ihdr))
    png.append(contentsOf: chunk("PLTE", plte))
    if !trns.isEmpty { png.append(contentsOf: chunk("tRNS", trns)) }
    png.append(contentsOf: chunk("IDAT", idat))
    png.append(contentsOf: chunk("IEND", []))
    return Data(png)
}

func optimizePNG(_ data: Data) -> Data {
    let fm = FileManager.default
    let candidates = ["/opt/homebrew/bin/oxipng", "/usr/local/bin/oxipng"]
    guard let oxipng = candidates.first(where: { fm.isExecutableFile(atPath: $0) }) else { return data }
    let tmp = fm.temporaryDirectory.appendingPathComponent("redroom-icon-\(UUID().uuidString).png")
    defer { try? fm.removeItem(at: tmp) }
    try! data.write(to: tmp)
    let p = Process()
    p.executableURL = URL(fileURLWithPath: oxipng)
    p.arguments = ["-o", "max", "--zopfli", "--strip", "all", tmp.path]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try! p.run(); p.waitUntilExit()
    return (try? Data(contentsOf: tmp)) ?? data
}

let outPath = CommandLine.arguments[1]
if outPath.hasSuffix(".icns") {
    let specs: [(String, Int)] = [
        ("ic11", 32), ("ic12", 64), ("ic07", 128),
        ("ic13", 256), ("ic14", 512), ("ic10", 1024),
    ]
    var body = Data()
    for (tag, px) in specs {
        let png = optimizePNG(encodeIndexedPNG(cg: renderIcon(px: px), maxColors: px <= 128 ? 80 : 64))
        body.append(contentsOf: tag.utf8)
        var size = UInt32(png.count + 8).bigEndian
        withUnsafeBytes(of: &size) { body.append(contentsOf: $0) }
        body.append(png)
    }
    var icns = Data("icns".utf8)
    var total = UInt32(body.count + 8).bigEndian
    withUnsafeBytes(of: &total) { icns.append(contentsOf: $0) }
    icns.append(body)
    try! icns.write(to: URL(fileURLWithPath: outPath))
} else {
    let px = CommandLine.arguments.count > 2 ? (Int(CommandLine.arguments[2]) ?? 1024) : 1024
    let png = optimizePNG(encodeIndexedPNG(cg: renderIcon(px: px), maxColors: 128))
    try! png.write(to: URL(fileURLWithPath: outPath))
}
