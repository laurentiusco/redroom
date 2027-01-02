import SwiftUI
import AppKit
import UniformTypeIdentifiers

enum PhotoSort: String, CaseIterable, Identifiable {
    case name, dateCreated, dateModified
    var id: String { rawValue }
    var title: String {
        switch self {
        case .name: "Name"
        case .dateCreated: "Date Created"
        case .dateModified: "Date Modified"
        }
    }
}

/// What the canvas is showing right now. `isFull == false` means a fast, low-res
/// placeholder (the thumbnail) is up while the full-resolution decode finishes.
struct DisplayedImage {
    let url: URL
    let image: NSImage
    let pixelSize: CGSize
    let isFull: Bool
}

struct PhotoSection: Identifiable, Equatable {
    let id: String
    let title: String
    let start: Int
    /// Rows carry their own URLs so a stale row never indexes into a shrunken list.
    let urls: [URL]
    var range: Range<Int> { start..<(start + urls.count) }
}

struct Toast: Equatable {
    let id: Int
    let text: String
}

private enum UndoAction {
    case trash(original: URL, trashed: URL, index: Int)
    case rotate(url: URL, clockwise: Bool)

    var title: String {
        switch self {
        case .trash: "Undo Move to Trash"
        case .rotate: "Undo Rotate"
        }
    }
}

@MainActor
@Observable
final class Viewer {
    static let shared = Viewer()

    private(set) var items: [URL] = [] {
        didSet { sections = Self.makeSections(items, root: folder) }
    }
    /// Runs of consecutive photos that share a folder (one per subfolder).
    private(set) var sections: [PhotoSection] = []
    private(set) var isScanning = false
    var includeSubfolders: Bool {
        didSet {
            guard oldValue != includeSubfolders else { return }
            defaults.set(includeSubfolders, forKey: "includeSubfolders")
            if let openedFolder { openFolder(openedFolder, select: current) }
        }
    }
    private(set) var index = 0
    private(set) var folder: URL?
    private(set) var displayed: DisplayedImage?
    private(set) var zoomPercent = 100
    private(set) var isFit = true
    private(set) var toast: Toast?
    /// Bumped when a file's pixels change on disk (e.g. rotation) so thumbnails reload.
    private(set) var revisions: [URL: Int] = [:]
    private(set) var recents: [URL] = []
    private(set) var isPlaying = false
    var showInspector = false
    var sortOrder: PhotoSort {
        didSet {
            guard oldValue != sortOrder else { return }
            defaults.set(sortOrder.rawValue, forKey: "sortOrder")
            resort()
        }
    }
    var slideshowInterval: Double {
        didSet { defaults.set(slideshowInterval, forKey: "slideshowInterval") }
    }

    private var undoStack: [UndoAction] = []
    var undoTitle: String? { undoStack.last?.title }

    @ObservationIgnored let canvas = CanvasController()
    @ObservationIgnored private let defaults = UserDefaults.standard
    @ObservationIgnored private var fullCache: [URL: LoadedImage] = [:]
    @ObservationIgnored private var inflight: [URL: Task<LoadedImage?, Never>] = [:]
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var playTask: Task<Void, Never>?
    @ObservationIgnored private var watcher: FolderWatcher?
    @ObservationIgnored private var toastCounter = 0
    @ObservationIgnored private var scanGeneration = 0
    @ObservationIgnored private var isRecursive = false
    @ObservationIgnored private var openedFolder: URL?
    nonisolated static let scanLimit = 50_000

    init() {
        sortOrder = PhotoSort(rawValue: defaults.string(forKey: "sortOrder") ?? "") ?? .name
        slideshowInterval = defaults.object(forKey: "slideshowInterval") as? Double ?? 3
        includeSubfolders = defaults.object(forKey: "includeSubfolders") as? Bool ?? true
        recents = (defaults.stringArray(forKey: "recents") ?? [])
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    var current: URL? { items.indices.contains(index) ? items[index] : nil }

    var title: String { current?.lastPathComponent ?? "Loupe" }
    var subtitle: String {
        guard !items.isEmpty else { return "" }
        var text = "\(index + 1) of \(items.count)"
        if sections.count > 1, let section = sections.first(where: { $0.range.contains(index) }) {
            text += "  ·  \(section.title)"
        }
        if let d = displayed, d.url == current {
            text += "  ·  \(Int(d.pixelSize.width)) × \(Int(d.pixelSize.height))"
        }
        return text
    }

    // MARK: Opening

    func open(_ urls: [URL]) {
        guard let first = urls.first else { return }
        if urls.count == 1 {
            Self.isDirectory(first) ? openFolder(first, select: nil) : openFile(first)
        } else {
            // A multi-selection from Finder: show exactly those (expanding any folders).
            let recursive = includeSubfolders
            let list = urls.flatMap {
                Self.isDirectory($0) ? Self.scan($0, recursive: recursive) : (Self.isImage($0) ? [$0.standardizedFileURL] : [])
            }
            let parent = first.deletingLastPathComponent()
            let common = urls.allSatisfy { $0.deletingLastPathComponent() == parent } ? parent : nil
            load(list, root: common, recursive: false, select: nil, watch: false)
            openedFolder = nil
        }
    }

    /// A single photo: flip through its own folder (siblings only), starting on it.
    private func openFile(_ file: URL) {
        let dir = file.deletingLastPathComponent()
        var list = Self.images(in: dir)
        let selected = file.standardizedFileURL
        if !list.contains(where: { Self.samePath($0, selected) }) { list.append(selected) }
        load(list, root: dir, recursive: false, select: selected, watch: true)
        openedFolder = nil
        defaults.set(false, forKey: "lastOpenWasFolder")
        defaults.set(dir.path, forKey: "lastFolder")
    }

    /// A folder: scanned in the background (including subfolders when enabled).
    func openFolder(_ dir: URL, select: URL?) {
        let recursive = includeSubfolders
        scanGeneration += 1
        let generation = scanGeneration
        isScanning = true
        openedFolder = dir
        defaults.set(true, forKey: "lastOpenWasFolder")
        defaults.set(dir.path, forKey: "lastFolder")
        Task {
            let list = await Task.detached(priority: .userInitiated) { Self.scan(dir, recursive: recursive) }.value
            guard generation == scanGeneration else { return }
            isScanning = false
            load(list, root: dir, recursive: recursive, select: select, watch: true)
            if list.count >= Self.scanLimit { flash("Showing the first \(Self.scanLimit) photos") }
        }
    }

    private func load(_ list: [URL], root: URL?, recursive: Bool, select: URL?, watch: Bool) {
        stopSlideshow()
        fullCache.removeAll()
        undoStack.removeAll()
        folder = root
        isRecursive = recursive
        items = sorted(list)
        index = select.flatMap { sel in items.firstIndex { Self.samePath($0, sel) } } ?? 0
        displayed = nil
        showCurrent()

        watcher = (watch ? root : nil).flatMap { url in
            FolderWatcher(url: url) { [weak self] in
                MainActor.assumeIsolated { self?.folderDidChange() }
            }
        }
        if watch, let root { addRecent(root) }
        if items.isEmpty { flash("No photos found") }
    }

    /// Reopens wherever you left off last time.
    func restoreLastSession() {
        let fm = FileManager.default
        let photo = defaults.string(forKey: "lastPhoto").map { URL(fileURLWithPath: $0) }
        if defaults.bool(forKey: "lastOpenWasFolder"),
           let dir = defaults.string(forKey: "lastFolder"), fm.fileExists(atPath: dir) {
            openFolder(URL(fileURLWithPath: dir), select: photo)
        } else if let photo, fm.fileExists(atPath: photo.path) {
            open([photo])
        } else if let dir = defaults.string(forKey: "lastFolder"), fm.fileExists(atPath: dir) {
            open([URL(fileURLWithPath: dir)])
        }
    }

    func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image]
        panel.prompt = "Open"
        if panel.runModal() == .OK { open(panel.urls) }
    }

    private func addRecent(_ folder: URL) {
        let url = folder.resolvingSymlinksInPath()
        recents = recents.map { $0.resolvingSymlinksInPath() }
        recents.removeAll { $0 == url }
        recents.insert(url, at: 0)
        recents = Array(recents.prefix(10))
        defaults.set(recents.map(\.path), forKey: "recents")
    }

    func clearRecents() {
        recents = []
        defaults.removeObject(forKey: "recents")
    }

    nonisolated static func isDirectory(_ url: URL) -> Bool {
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &dir) && dir.boolValue
    }

    nonisolated static func images(in directory: URL) -> [URL] {
        let keys: [URLResourceKey] = [.contentTypeKey, .isRegularFileKey, .creationDateKey, .contentModificationDateKey]
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []
        return contents.filter(isImage).map(\.standardizedFileURL)
    }

    nonisolated static func samePath(_ a: URL, _ b: URL) -> Bool {
        a == b || a.resolvingSymlinksInPath().path == b.resolvingSymlinksInPath().path
    }

    /// Every image in a folder tree. Skips hidden files and packages (e.g. a Photos library).
    nonisolated static func scan(_ dir: URL, recursive: Bool) -> [URL] {
        guard recursive else { return images(in: dir) }
        guard let walker = FileManager.default.enumerator(
            at: dir, includingPropertiesForKeys: [.contentTypeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var found: [URL] = []
        for case let url as URL in walker where isImage(url) {
            found.append(url.standardizedFileURL)
            if found.count >= scanLimit { break }
        }
        return found
    }

    nonisolated static func makeSections(_ items: [URL], root: URL?) -> [PhotoSection] {
        var sections: [PhotoSection] = []
        var start = 0
        let rootPath = root?.standardizedFileURL.path
        func title(for dir: URL) -> String {
            let path = dir.standardizedFileURL.path
            if let rootPath, path.hasPrefix(rootPath + "/") {
                return path.dropFirst(rootPath.count + 1).split(separator: "/").joined(separator: " › ")
            }
            return dir.lastPathComponent
        }
        for i in items.indices {
            let dir = items[i].deletingLastPathComponent()
            let isLast = i == items.count - 1
            if isLast || items[i + 1].deletingLastPathComponent() != dir {
                sections.append(PhotoSection(id: dir.path, title: title(for: dir), start: start, urls: Array(items[start...i])))
                start = i + 1
            }
        }
        return sections
    }

    nonisolated static func isImage(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.contentTypeKey, .isRegularFileKey]),
              values.isRegularFile == true,
              let type = values.contentType else { return false }
        return type.conforms(to: .image)
    }

    /// Groups photos by folder (parent before its subfolders, natural name order),
    /// then sorts within each folder by the chosen order.
    private func sorted(_ urls: [URL]) -> [URL] {
        let groups = Dictionary(grouping: urls) { $0.deletingLastPathComponent().standardizedFileURL.pathComponents }
        let dirs = groups.keys.sorted { a, b in
            for (x, y) in zip(a, b) where x != y {
                return x.localizedStandardCompare(y) == .orderedAscending
            }
            return a.count < b.count
        }
        return dirs.flatMap { sortedInFolder(groups[$0]!) }
    }

    private func sortedInFolder(_ urls: [URL]) -> [URL] {
        func byName(_ a: URL, _ b: URL) -> Bool {
            a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
        }
        func date(_ url: URL, _ key: URLResourceKey) -> Date {
            let values = try? url.resourceValues(forKeys: [key])
            return (key == .creationDateKey ? values?.creationDate : values?.contentModificationDate) ?? .distantPast
        }
        switch sortOrder {
        case .name:
            return urls.sorted(by: byName)
        case .dateCreated, .dateModified:
            let key: URLResourceKey = sortOrder == .dateCreated ? .creationDateKey : .contentModificationDateKey
            let dates = Dictionary(urls.map { ($0, date($0, key)) }, uniquingKeysWith: { a, _ in a })
            return urls.sorted { dates[$0]! == dates[$1]! ? byName($0, $1) : dates[$0]! < dates[$1]! }
        }
    }

    private func resort() {
        let keep = current
        items = sorted(items)
        index = keep.flatMap { items.firstIndex(of: $0) } ?? 0
    }

    /// Picks up photos added, removed or renamed anywhere in the folder by other apps.
    private func folderDidChange() {
        guard let folder, !isScanning else { return }
        let recursive = isRecursive
        let generation = scanGeneration
        Task {
            let fresh = await Task.detached(priority: .utility) { Self.scan(folder, recursive: recursive) }.value
            guard generation == scanGeneration, folder == self.folder else { return }
            guard Set(fresh) != Set(items) else { return }
            let keep = current
            let added = Set(fresh).subtracting(items).count
            items = sorted(fresh)
            if let keep, let i = items.firstIndex(of: keep) {
                index = i
            } else {
                index = min(index, max(0, items.count - 1))
                displayed = nil
                showCurrent()
            }
            if added > 0 { flash(added == 1 ? "1 new photo" : "\(added) new photos") }
        }
    }

    // MARK: Navigation

    /// User-driven navigation. Keeps a running slideshow going, restarting its timer.
    func go(to newIndex: Int) {
        guard !items.isEmpty else { return }
        if newIndex >= items.count, index == items.count - 1 { flash("Last photo") }
        if newIndex < 0, index == 0 { flash("First photo") }
        step(to: newIndex)
        if isPlaying { scheduleNextSlide() }
    }

    func next() { go(to: index + 1) }
    func previous() { go(to: index - 1) }
    func first() { go(to: 0) }
    func last() { go(to: items.count - 1) }

    private func step(to newIndex: Int) {
        guard !items.isEmpty else { return }
        let clamped = max(0, min(items.count - 1, newIndex))
        guard clamped != index || displayed?.url != items[clamped] else { return }
        index = clamped
        showCurrent()
    }

    // MARK: Slideshow

    func toggleSlideshow() {
        isPlaying ? stopSlideshow() : startSlideshow()
    }

    func startSlideshow() {
        guard items.count > 1, !isPlaying else { return }
        isPlaying = true
        flash("Slideshow · \(Int(slideshowInterval))s")
        scheduleNextSlide()
    }

    func stopSlideshow() {
        guard isPlaying else { return }
        isPlaying = false
        playTask?.cancel()
        flash("Slideshow paused")
    }

    private func scheduleNextSlide() {
        playTask?.cancel()
        playTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(self?.slideshowInterval ?? 3))
            guard let self, !Task.isCancelled, self.isPlaying else { return }
            self.step(to: self.index + 1 < self.items.count ? self.index + 1 : 0)
            self.scheduleNextSlide()
        }
    }

    // MARK: Loading

    private func showCurrent(refresh: Bool = false) {
        loadTask?.cancel()
        guard let url = current else {
            displayed = nil
            return
        }
        defaults.set(url.path, forKey: "lastPhoto")
        evictDistantImages()

        if let full = fullCache[url] {
            displayed = DisplayedImage(url: url, image: full.image, pixelSize: full.pixelSize, isFull: true)
            prefetchNeighbors()
            return
        }

        // Show the thumbnail instantly (if we have one), then swap in the full decode.
        if let thumb = Thumbnails.shared.cached(url) {
            displayed = DisplayedImage(url: url, image: thumb.image, pixelSize: thumb.pixelSize, isFull: false)
        }
        let needsPlaceholder = refresh || displayed?.url != url
        let revision = revisions[url, default: 0]

        loadTask = Task { [weak self] in
            if needsPlaceholder, let thumb = await Thumbnails.shared.thumbnail(for: url, priority: .veryHigh) {
                guard let self, !Task.isCancelled, self.current == url else { return }
                if refresh || self.displayed?.url != url {
                    self.displayed = DisplayedImage(url: url, image: thumb.image, pixelSize: thumb.pixelSize, isFull: false)
                }
            }
            // Holding an arrow key flips faster than full decodes; only decode where we land.
            try? await Task.sleep(for: .milliseconds(15))
            guard let self, !Task.isCancelled else { return }
            let full = await self.fullImage(for: url)
            guard !Task.isCancelled, self.current == url, self.revisions[url, default: 0] == revision, let full else { return }
            self.displayed = DisplayedImage(url: url, image: full.image, pixelSize: full.pixelSize, isFull: true)
            self.prefetchNeighbors()
        }
    }

    private func fullImage(for url: URL) async -> LoadedImage? {
        if let cached = fullCache[url] { return cached }
        if let running = inflight[url] { return await running.value }
        let revision = revisions[url, default: 0]
        let task = Task.detached(priority: .userInitiated) { ImageDecoder.decodeFull(url) }
        inflight[url] = task
        let result = await task.value
        guard revisions[url, default: 0] == revision else { return nil }   // file changed mid-decode
        inflight[url] = nil
        if let result, isNearCurrent(url) { fullCache[url] = result }
        return result
    }

    private func prefetchNeighbors() {
        for offset in [1, -1] {
            let i = index + offset
            guard items.indices.contains(i) else { continue }
            let url = items[i]
            if fullCache[url] == nil && inflight[url] == nil {
                Task { _ = await self.fullImage(for: url) }
            }
        }
    }

    private func isNearCurrent(_ url: URL) -> Bool {
        guard !items.isEmpty else { return false }
        let lo = max(0, index - 2), hi = min(items.count - 1, index + 2)
        return items[lo...hi].contains(url)
    }

    private func evictDistantImages() {
        fullCache = fullCache.filter { isNearCurrent($0.key) }
    }

    /// Forget everything cached about a file whose contents changed.
    private func invalidate(_ url: URL) {
        fullCache[url] = nil
        inflight[url] = nil
        Thumbnails.shared.remove(url)
        revisions[url, default: 0] += 1
    }

    // MARK: Zoom feedback

    func zoomChanged(percent: Int, isFit: Bool, userInitiated: Bool) {
        if zoomPercent != percent { zoomPercent = percent }
        if self.isFit != isFit { self.isFit = isFit }
        if userInitiated { flash(isFit ? "Fit" : "\(percent)%") }
    }

    func flash(_ text: String) {
        toastCounter += 1
        let id = toastCounter
        withAnimation(.easeOut(duration: 0.12)) { toast = Toast(id: id, text: text) }
        Task {
            try? await Task.sleep(for: .milliseconds(1100))
            if toast?.id == id {
                withAnimation(.easeIn(duration: 0.25)) { toast = nil }
            }
        }
    }

    // MARK: File actions

    func reveal(_ target: URL? = nil) {
        guard let url = target ?? current else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func copy(_ target: URL? = nil) {
        guard let url = target ?? current else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([url as NSURL])
        if let full = fullCache[url], let tiff = full.image.tiffRepresentation {
            pb.setData(tiff, forType: .tiff)
        }
        flash("Copied")
    }

    func open(_ url: URL, withApplicationAt app: URL) {
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
    }

    /// Rotates by rewriting the orientation tag — instant and lossless.
    func rotate(clockwise: Bool, _ target: URL? = nil, recordUndo: Bool = true) {
        guard let url = target ?? current else { return }
        do {
            try ImageRotator.rotate(url, clockwise: clockwise)
        } catch {
            flash("This file type can’t be rotated")
            return
        }
        if recordUndo { undoStack.append(.rotate(url: url, clockwise: clockwise)) }
        invalidate(url)
        if url == current { showCurrent(refresh: true) }
    }

    func trash(_ target: URL? = nil) {
        guard let url = target ?? current, let i = items.firstIndex(of: url) else { return }
        do {
            var resulting: NSURL?
            try FileManager.default.trashItem(at: url, resultingItemURL: &resulting)
            if let trashed = resulting as URL? {
                undoStack.append(.trash(original: url, trashed: trashed, index: i))
            }
            fullCache[url] = nil
            items.remove(at: i)
            if i < index {
                index -= 1
            } else if i == index {
                if index >= items.count { index = max(0, items.count - 1) }
                displayed = nil
                showCurrent()
            }
            flash("Moved to Trash  ·  ⌘Z to undo")
        } catch {
            flash("Couldn’t move to Trash")
        }
    }

    func undo() {
        guard let action = undoStack.popLast() else { return }
        switch action {
        case let .trash(original, trashed, at):
            do {
                try FileManager.default.moveItem(at: trashed, to: original)
            } catch {
                flash("Couldn’t restore")
                return
            }
            if !items.contains(original) { items.insert(original, at: min(at, items.count)) }
            index = items.firstIndex(of: original) ?? index
            displayed = nil
            showCurrent()
            flash("Restored")
        case let .rotate(url, clockwise):
            if let i = items.firstIndex(of: url) { step(to: i) }
            rotate(clockwise: !clockwise, url, recordUndo: false)
        }
    }

    /// Right-click menu for the photo canvas.
    func contextMenu(for url: URL) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(ActionMenuItem("Copy", symbol: "doc.on.doc") { [weak self] in self?.copy(url) })
        menu.addItem(ActionMenuItem("Show in Finder", symbol: "folder") { [weak self] in self?.reveal(url) })

        let openWith = NSMenuItem(title: "Open With", action: nil, keyEquivalent: "")
        openWith.image = NSImage(systemSymbolName: "arrow.up.forward.app", accessibilityDescription: nil)
        let apps = NSMenu()
        let me = Bundle.main.bundleURL
        for app in NSWorkspace.shared.urlsForApplications(toOpen: url) where app != me {
            let name = FileManager.default.displayName(atPath: app.path).replacingOccurrences(of: ".app", with: "")
            let item = ActionMenuItem(name) { [weak self] in self?.open(url, withApplicationAt: app) }
            let icon = NSWorkspace.shared.icon(forFile: app.path)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
            apps.addItem(item)
        }
        openWith.submenu = apps
        menu.addItem(openWith)

        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Rotate Left", symbol: "rotate.left") { [weak self] in self?.rotate(clockwise: false, url) })
        menu.addItem(ActionMenuItem("Rotate Right", symbol: "rotate.right") { [weak self] in self?.rotate(clockwise: true, url) })
        menu.addItem(.separator())
        menu.addItem(ActionMenuItem("Move to Trash", symbol: "trash") { [weak self] in self?.trash(url) })
        return menu
    }
}

/// NSMenuItem that runs a closure.
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, symbol: String? = nil, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        if let symbol { image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil) }
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    @objc private func fire() { handler() }
}

/// Thin handle the menus/toolbar use to drive the AppKit zoom view.
@MainActor
final class CanvasController {
    weak var view: ZoomableImageView?

    func zoomIn() { view?.zoom(by: 1.4) }
    func zoomOut() { view?.zoom(by: 1 / 1.4) }
    func fit() { view?.zoomToFit(animated: true) }
    func actualSize() { view?.zoom(toPercent: 100) }
    func zoom(toPercent percent: Int) { view?.zoom(toPercent: percent) }
}
