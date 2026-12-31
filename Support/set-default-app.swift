// Makes an app the default for photo and/or video file types.
// Usage: swift Support/set-default-app.swift /Applications/Redroom.app [--photos-only|--videos-only]
// Undo per type in Finder: Get Info -> Open with -> pick an app -> Change All.
import AppKit
import ImageIO
import UniformTypeIdentifiers

let app = URL(fileURLWithPath: CommandLine.arguments[1])
let args = Set(CommandLine.arguments.dropFirst(2))
let doPhotos = !args.contains("--videos-only")
let doVideos = !args.contains("--photos-only")

var types: Set<UTType> = []
if doPhotos {
    let photoIds: [String] = [
        UTType.jpeg.identifier, UTType.png.identifier, UTType.heic.identifier, UTType.heif.identifier,
        UTType.gif.identifier, UTType.tiff.identifier, UTType.bmp.identifier, UTType.webP.identifier,
        UTType.svg.identifier, "public.avif", "public.jpeg-xl", "public.jpeg-2000",
        "com.adobe.raw-image", "public.camera-raw-image",
    ]
    for id in photoIds { if let t = UTType(id) { types.insert(t) } }
    for id in (CGImageSourceCopyTypeIdentifiers() as? [String]) ?? [] {
        if let t = UTType(id), t.conforms(to: .rawImage) { types.insert(t) }
    }
}
if doVideos {
    let videoIds = [
        UTType.mpeg4Movie.identifier, UTType.quickTimeMovie.identifier, "com.apple.m4v-video",
        "public.mpeg", "public.mpeg-2-transport-stream", "public.avi",
        "org.matroska.mkv", "org.webmproject.webm", "com.adobe.flash-video",
    ]
    for id in videoIds { if let t = UTType(id) { types.insert(t) } }
    for ext in ["mp4", "mov", "m4v", "mkv", "webm", "ts", "m2ts", "avi", "flv"] {
        if let t = UTType(filenameExtension: ext) { types.insert(t) }
    }
}

let group = DispatchGroup()
var failures: [String] = []
for type in types.sorted(by: { $0.identifier < $1.identifier }) {
    group.enter()
    NSWorkspace.shared.setDefaultApplication(at: app, toOpen: type) { error in
        if let error { failures.append("\(type.identifier): \(error.localizedDescription)") }
        group.leave()
    }
}
group.notify(queue: .main) {
    print("Set default for \(types.count - failures.count) of \(types.count) types")
    failures.forEach { print("  failed:", $0) }
    exit(failures.isEmpty ? 0 : 1)
}
dispatchMain()
