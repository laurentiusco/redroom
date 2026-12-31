// Makes an app the default for photo file types.
// Usage: swift Support/set-default-app.swift /Applications/Redroom.app
// Undo per type in Finder: Get Info → Open with → pick an app → Change All.
import AppKit
import ImageIO
import UniformTypeIdentifiers

let app = URL(fileURLWithPath: CommandLine.arguments[1])

// Common photo formats, plus every camera RAW format ImageIO can read.
var identifiers: Set<String> = [
    UTType.jpeg.identifier, UTType.png.identifier, UTType.heic.identifier, UTType.heif.identifier,
    UTType.gif.identifier, UTType.tiff.identifier, UTType.bmp.identifier, UTType.webP.identifier,
    UTType.svg.identifier, "public.avif", "public.jpeg-xl", "public.jpeg-2000",
    "com.adobe.raw-image", "public.camera-raw-image",
]
for id in (CGImageSourceCopyTypeIdentifiers() as? [String]) ?? [] {
    if let type = UTType(id), type.conforms(to: .rawImage) { identifiers.insert(id) }
}

let group = DispatchGroup()
var failures: [String] = []
for id in identifiers.sorted() {
    guard let type = UTType(id) else { continue }
    group.enter()
    NSWorkspace.shared.setDefaultApplication(at: app, toOpen: type) { error in
        if let error { failures.append("\(id): \(error.localizedDescription)") }
        group.leave()
    }
}
group.notify(queue: .main) {
    print("Set default for \(identifiers.count - failures.count) of \(identifiers.count) types")
    failures.forEach { print("  failed:", $0) }
    exit(failures.isEmpty ? 0 : 1)
}
dispatchMain()
