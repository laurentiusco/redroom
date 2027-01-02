import AppKit
import ImageIO
import UniformTypeIdentifiers

struct LoadedImage {
    let image: NSImage
    /// Full-resolution, orientation-corrected pixel size of the *original* file.
    let pixelSize: CGSize
}

enum ImageDecoder {
    static func source(_ url: URL) -> CGImageSource? {
        CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    static func orientedPixelSize(_ source: CGImageSource) -> CGSize? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue,
              let h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue,
              w > 0, h > 0 else { return nil }
        let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        return (5...8).contains(orientation) ? CGSize(width: h, height: w) : CGSize(width: w, height: h)
    }

    /// Fully decoded, orientation-corrected image, ready to draw without a hitch.
    static func decodeFull(_ url: URL) -> LoadedImage? {
        guard let src = source(url), let size = orientedPixelSize(src) else { return fallback(url) }

        // Animated GIFs: let NSImageView animate them.
        if CGImageSourceGetCount(src) > 1,
           let type = CGImageSourceGetType(src) as String?, type == UTType.gif.identifier,
           let image = NSImage(contentsOf: url) {
            return LoadedImage(image: image, pixelSize: size)
        }

        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(max(size.width, size.height)),
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else {
            return fallback(url)
        }
        let pixels = CGSize(width: cg.width, height: cg.height)
        return LoadedImage(image: NSImage(cgImage: cg, size: pixels), pixelSize: pixels)
    }

    static func thumbnail(_ url: URL, maxPixel: Int) -> LoadedImage? {
        guard let src = source(url), let size = orientedPixelSize(src) else {
            return fallback(url)
        }
        // RAW files carry a big embedded JPEG preview; using it is ~50x faster than developing the RAW.
        let isRaw = (CGImageSourceGetType(src) as String?).flatMap { UTType($0) }?.conforms(to: .rawImage) ?? false
        let options: [CFString: Any] = [
            isRaw ? kCGImageSourceCreateThumbnailFromImageIfAbsent : kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else {
            return fallback(url)
        }
        return LoadedImage(image: NSImage(cgImage: cg, size: CGSize(width: cg.width, height: cg.height)), pixelSize: size)
    }

    /// For formats ImageIO can't read (e.g. SVG), fall back to NSImage.
    static func fallback(_ url: URL) -> LoadedImage? {
        guard let image = NSImage(contentsOf: url), image.isValid else { return nil }
        var size = image.size
        if let rep = image.representations.first, rep.pixelsWide > 0, rep.pixelsHigh > 0 {
            size = CGSize(width: rep.pixelsWide, height: rep.pixelsHigh)
        }
        return LoadedImage(image: image, pixelSize: size)
    }
}

// MARK: - Thumbnails

private final class ThumbBox {
    let value: LoadedImage
    init(_ value: LoadedImage) { self.value = value }
}

private final class ThumbnailOperation: Operation, @unchecked Sendable {
    let url: URL
    let cache: NSCache<NSURL, ThumbBox>
    private(set) var result: LoadedImage?

    init(url: URL, cache: NSCache<NSURL, ThumbBox>) {
        self.url = url
        self.cache = cache
    }

    override func main() {
        guard !isCancelled else { return }
        if let hit = cache.object(forKey: url as NSURL) {
            result = hit.value
            return
        }
        result = ImageDecoder.thumbnail(url, maxPixel: Thumbnails.maxPixel)
        if let result { cache.setObject(ThumbBox(result), forKey: url as NSURL) }
    }
}

final class Thumbnails: @unchecked Sendable {
    static let shared = Thumbnails()
    static let maxPixel = 360

    private let cache: NSCache<NSURL, ThumbBox> = {
        let c = NSCache<NSURL, ThumbBox>()
        c.countLimit = 3000
        return c
    }()

    private let queue: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = max(2, ProcessInfo.processInfo.activeProcessorCount - 2)
        q.qualityOfService = .userInitiated
        return q
    }()

    func cached(_ url: URL) -> LoadedImage? {
        cache.object(forKey: url as NSURL)?.value
    }

    func remove(_ url: URL) {
        cache.removeObject(forKey: url as NSURL)
    }

    func thumbnail(for url: URL, priority: Operation.QueuePriority = .normal) async -> LoadedImage? {
        if let hit = cached(url) { return hit }
        let op = ThumbnailOperation(url: url, cache: cache)
        op.queuePriority = priority
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                // Runs exactly once, whether the operation finished or was cancelled.
                op.completionBlock = { [unowned op] in continuation.resume(returning: op.result) }
                queue.addOperation(op)
            }
        } onCancel: {
            op.cancel()
        }
    }
}

// MARK: - Metadata

struct PhotoMetadata {
    struct Row: Identifiable {
        let label: String
        let value: String
        var id: String { label }
    }

    var file: [Row] = []
    var capture: [Row] = []
    var coordinate: (lat: Double, lon: Double)?

    static func read(_ url: URL) -> PhotoMetadata {
        var meta = PhotoMetadata()
        let values = try? url.resourceValues(forKeys: [
            .fileSizeKey, .creationDateKey, .contentModificationDateKey, .localizedTypeDescriptionKey,
        ])
        let src = ImageDecoder.source(url)
        let props = src.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] } ?? [:]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let gps = props[kCGImagePropertyGPSDictionary] as? [CFString: Any] ?? [:]

        func add(_ rows: inout [Row], _ label: String, _ value: String?) {
            if let value, !value.trimmingCharacters(in: .whitespaces).isEmpty {
                rows.append(Row(label: label, value: value))
            }
        }

        // File
        add(&meta.file, "Name", url.lastPathComponent)
        add(&meta.file, "Kind", values?.localizedTypeDescription)
        if let size = src.flatMap(ImageDecoder.orientedPixelSize) {
            let mp = size.width * size.height / 1_000_000
            add(&meta.file, "Dimensions", "\(Int(size.width)) × \(Int(size.height))" + (mp >= 0.1 ? String(format: "  (%.1f MP)", mp) : ""))
        }
        if let bytes = values?.fileSize {
            add(&meta.file, "Size", ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
        }
        add(&meta.file, "Color Profile", props[kCGImagePropertyProfileName] as? String)
        add(&meta.file, "Created", values?.creationDate?.formatted(date: .abbreviated, time: .shortened))
        add(&meta.file, "Modified", values?.contentModificationDate?.formatted(date: .abbreviated, time: .shortened))

        // Capture
        if let raw = exif[kCGImagePropertyExifDateTimeOriginal] as? String {
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy:MM:dd HH:mm:ss"
            add(&meta.capture, "Taken", f.date(from: raw)?.formatted(date: .abbreviated, time: .shortened) ?? raw)
        }
        let make = (tiff[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        let model = (tiff[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        add(&meta.capture, "Camera", model.lowercased().hasPrefix(make.lowercased()) ? model : "\(make) \(model)")
        add(&meta.capture, "Lens", exif[kCGImagePropertyExifLensModel] as? String)

        var exposure: [String] = []
        if let fl = (exif[kCGImagePropertyExifFocalLength] as? NSNumber)?.doubleValue {
            exposure.append(String(format: fl.rounded() == fl ? "%.0f mm" : "%.1f mm", fl))
        }
        if let fn = (exif[kCGImagePropertyExifFNumber] as? NSNumber)?.doubleValue {
            exposure.append(String(format: "ƒ/%.1f", fn).replacingOccurrences(of: ".0", with: ""))
        }
        if let t = (exif[kCGImagePropertyExifExposureTime] as? NSNumber)?.doubleValue, t > 0 {
            exposure.append(t < 1 ? "1/\(Int((1 / t).rounded())) s" : String(format: "%g s", t))
        }
        if let iso = (exif[kCGImagePropertyExifISOSpeedRatings] as? [NSNumber])?.first {
            exposure.append("ISO \(iso.intValue)")
        }
        if !exposure.isEmpty { add(&meta.capture, "Exposure", exposure.joined(separator: "  ·  ")) }

        if let lat = (gps[kCGImagePropertyGPSLatitude] as? NSNumber)?.doubleValue,
           let lon = (gps[kCGImagePropertyGPSLongitude] as? NSNumber)?.doubleValue {
            let la = (gps[kCGImagePropertyGPSLatitudeRef] as? String) == "S" ? -lat : lat
            let lo = (gps[kCGImagePropertyGPSLongitudeRef] as? String) == "W" ? -lon : lon
            meta.coordinate = (la, lo)
            add(&meta.capture, "Location", String(format: "%.5f, %.5f", la, lo))
        }
        return meta
    }
}

// MARK: - Lossless rotation

enum ImageRotator {
    struct Unsupported: Error {}

    /// EXIF orientations as "mirror, then rotate clockwise by index × 90°".
    private static let plain = [1, 6, 3, 8]
    private static let mirrored = [2, 7, 4, 5]

    static func nextOrientation(_ current: Int, clockwise: Bool) -> Int {
        let table = mirrored.contains(current) ? mirrored : plain
        let i = table.firstIndex(of: current) ?? 0
        return table[(i + (clockwise ? 1 : 3)) % 4]
    }

    /// Rewrites only the orientation tag — pixel data is copied untouched, so there's
    /// no recompression and no quality loss (works for JPEG, HEIC, PNG, TIFF).
    static func rotate(_ url: URL, clockwise: Bool) throws {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(src),
              CGImageSourceGetCount(src) == 1 else { throw Unsupported() }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let current = (props?[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let next = nextOrientation(current, clockwise: clockwise)

        let fm = FileManager.default
        let scratch = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        defer { try? fm.removeItem(at: scratch) }
        let temp = scratch.appendingPathComponent(url.lastPathComponent)

        guard let dest = CGImageDestinationCreateWithURL(temp as CFURL, type, 1, nil) else { throw Unsupported() }
        let options: [CFString: Any] = [
            kCGImageDestinationOrientation: next,
            kCGImageDestinationMergeMetadata: true,
        ]
        guard CGImageDestinationCopyImageSource(dest, src, options as CFDictionary, nil) else { throw Unsupported() }
        _ = try fm.replaceItemAt(url, withItemAt: temp)
    }
}

// MARK: - Folder watching

/// Fires (coalesced, on the main queue) when anything changes in a folder tree.
final class FolderWatcher {
    private var stream: FSEventStreamRef?
    private let onChange: () -> Void

    init?(url: URL, onChange: @escaping () -> Void) {
        self.onChange = onChange
        var context = FSEventStreamContext(
            version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
        context.info = Unmanaged.passUnretained(self).toOpaque()
        let callback: FSEventStreamCallback = { _, info, _, _, _, _ in
            guard let info else { return }
            Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue().onChange()
        }
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, [url.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.4,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagNone)) else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
    }

    deinit {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
    }
}
