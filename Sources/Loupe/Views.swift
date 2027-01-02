import SwiftUI
import AppKit

private let canvasColor = Color(white: 0.085)

struct ContentView: View {
    @Environment(Viewer.self) private var viewer
    @State private var columns = NavigationSplitViewVisibility.all
    @State private var isDropTargeted = false

    var body: some View {
        @Bindable var viewer = viewer
        NavigationSplitView(columnVisibility: $columns) {
            ThumbnailSidebar()
                .navigationSplitViewColumnWidth(min: 110, ideal: 156, max: 300)
        } detail: {
            ViewerPane(isDropTargeted: isDropTargeted)
                .inspector(isPresented: $viewer.showInspector) {
                    InspectorView()
                        .inspectorColumnWidth(min: 240, ideal: 290, max: 380)
                }
                .toolbar { toolbarContent }
        }
        .navigationTitle(viewer.title)
        .navigationSubtitle(viewer.subtitle)
        .dropDestination(for: URL.self) { urls, _ in
            viewer.open(urls)
            return true
        } isTargeted: { isDropTargeted = $0 }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        let hasPhoto = viewer.current != nil
        ToolbarItemGroup(placement: .primaryAction) {
            Button { viewer.canvas.zoomOut() } label: {
                Label("Zoom Out", systemImage: "minus.magnifyingglass")
            }
            .help("Zoom Out (⌘−)")
            .disabled(!hasPhoto)

            Menu {
                Button("Zoom to Fit") { viewer.canvas.fit() }
                Divider()
                ForEach([25, 50, 100, 200, 400], id: \.self) { pct in
                    Button("\(pct)%") { viewer.canvas.zoom(toPercent: pct) }
                }
            } label: {
                Text(viewer.isFit ? "Fit" : "\(viewer.zoomPercent)%")
                    .monospacedDigit()
                    .frame(minWidth: 44)
            }
            .menuIndicator(.hidden)
            .help("Zoom level")
            .disabled(!hasPhoto)

            Button { viewer.canvas.zoomIn() } label: {
                Label("Zoom In", systemImage: "plus.magnifyingglass")
            }
            .help("Zoom In (⌘=)")
            .disabled(!hasPhoto)
        }

        ToolbarItemGroup(placement: .primaryAction) {
            Button { viewer.toggleSlideshow() } label: {
                Label(viewer.isPlaying ? "Pause Slideshow" : "Play Slideshow",
                      systemImage: viewer.isPlaying ? "pause.fill" : "play.fill")
            }
            .help(viewer.isPlaying ? "Pause Slideshow (P)" : "Play Slideshow (P)")
            .disabled(viewer.items.count < 2)
        }

        ToolbarItemGroup(placement: .primaryAction) {
            if let url = viewer.current {
                ShareLink(item: url)
                    .help("Share")
            }
            Button { viewer.showInspector.toggle() } label: {
                Label("Info", systemImage: "info.circle")
            }
            .help("Show Info (⌘I)")
        }
    }
}

// MARK: - Viewer

struct ViewerPane: View {
    @Environment(Viewer.self) private var viewer
    var isDropTargeted: Bool
    @State private var controlsVisible = false
    @State private var pinned = false
    @State private var hideTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            canvasColor.ignoresSafeArea()

            if viewer.items.isEmpty && viewer.isScanning {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Finding photos…").foregroundStyle(.secondary)
                }
            } else if viewer.items.isEmpty {
                EmptyState(isDropTargeted: isDropTargeted)
            } else {
                ImageCanvas(viewer: viewer, onHover: poke)
                navigationArrows
            }

            if let toast = viewer.toast {
                VStack {
                    Spacer()
                    ToastView(text: toast.text)
                        .padding(.bottom, 22)
                }
                .allowsHitTesting(false)
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
    }

    private var navigationArrows: some View {
        HStack {
            NavButton(systemName: "chevron.left", help: "Previous (←)") { viewer.previous() }
                .opacity(controlsVisible && viewer.index > 0 ? 1 : 0)
                .allowsHitTesting(viewer.index > 0)
            Spacer()
            NavButton(systemName: "chevron.right", help: "Next (→)") { viewer.next() }
                .opacity(controlsVisible && viewer.index < viewer.items.count - 1 ? 1 : 0)
                .allowsHitTesting(viewer.index < viewer.items.count - 1)
        }
        .padding(.horizontal, 18)
        .onHover { pinned = $0 }
        .animation(.easeOut(duration: 0.18), value: controlsVisible)
    }

    /// Show the arrows on mouse movement; fade them out when the mouse rests.
    private func poke(_ inside: Bool) {
        hideTask?.cancel()
        guard inside else {
            controlsVisible = false
            return
        }
        controlsVisible = true
        hideTask = Task {
            try? await Task.sleep(for: .seconds(1.8))
            guard !Task.isCancelled, !pinned else { return }
            controlsVisible = false
            // Get the cursor out of the way when you're just looking.
            let fullScreen = NSApp.keyWindow?.styleMask.contains(.fullScreen) == true
            if fullScreen || viewer.isPlaying { NSCursor.setHiddenUntilMouseMoves(true) }
        }
    }
}

private struct NavButton: View {
    let systemName: String
    let help: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(.white.opacity(hovering ? 1 : 0.85))
                .frame(width: 42, height: 42)
                .background(.black.opacity(hovering ? 0.6 : 0.38), in: Circle())
                .overlay(Circle().strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.12), value: hovering)
    }
}

private struct ToastView: View {
    let text: String
    var body: some View {
        Text(text)
            .font(.system(size: 13, weight: .medium))
            .monospacedDigit()
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(.black.opacity(0.62), in: Capsule())
            .overlay(Capsule().strokeBorder(.white.opacity(0.1), lineWidth: 0.5))
    }
}

private struct EmptyState: View {
    @Environment(Viewer.self) private var viewer
    var isDropTargeted: Bool

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 46, weight: .light))
                .foregroundStyle(.secondary)
                .padding(.bottom, 6)
            Text("Drop photos or a folder here")
                .font(.title3.weight(.medium))
            Text("Everything in the folder opens, ready to flip through.")
                .foregroundStyle(.secondary)
            Button("Open…") { viewer.presentOpenPanel() }
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .padding(.top, 10)
        }
        .padding(48)
        .background {
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 5]))
                .foregroundStyle(isDropTargeted ? Color.accentColor : .white.opacity(0.12))
                .background(
                    RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .fill(Color.accentColor.opacity(isDropTargeted ? 0.08 : 0))
                )
        }
        .animation(.easeOut(duration: 0.15), value: isDropTargeted)
    }
}

// MARK: - Sidebar

struct ThumbnailSidebar: View {
    @Environment(Viewer.self) private var viewer
    @State private var lastIndex = 0

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 4, pinnedViews: [.sectionHeaders]) {
                    let showHeaders = viewer.sections.count > 1
                    ForEach(viewer.sections) { section in
                        Section {
                            ForEach(Array(section.urls.enumerated()), id: \.element) { offset, url in
                                let i = section.start + offset
                                ThumbnailCell(url: url, isSelected: i == viewer.index, revision: viewer.revisions[url, default: 0])
                                    .id(url)
                                    .onTapGesture { viewer.go(to: i) }
                                    .padding(.horizontal, 10)
                            }
                        } header: {
                            if showHeaders {
                                FolderHeader(title: section.title, count: section.range.count,
                                             isCurrent: section.range.contains(viewer.index))
                            }
                        }
                    }
                }
                .padding(.bottom, 8)
                .padding(.top, viewer.sections.count > 1 ? 0 : 8)
            }
            .onChange(of: viewer.index) { _, new in
                // Keep a couple of upcoming photos visible in the direction of travel.
                let lookahead = new >= lastIndex ? min(new + 2, viewer.items.count - 1) : max(new - 2, 0)
                lastIndex = new
                guard viewer.items.indices.contains(lookahead) else { return }
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(viewer.items[lookahead]) }
            }
            .onChange(of: viewer.items) { _, items in
                if let url = viewer.current { proxy.scrollTo(url, anchor: .center) }
                lastIndex = viewer.index
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !viewer.items.isEmpty {
                HStack(spacing: 4) {
                    if viewer.isScanning {
                        ProgressView().controlSize(.mini)
                    }
                    if let folder = viewer.folder {
                        Text(folder.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Text("·")
                    }
                    Text("\(viewer.items.count)").monospacedDigit()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .padding(.horizontal, 10)
                .background(.bar)
            }
        }
    }
}

private struct FolderHeader: View {
    let title: String
    let count: Int
    let isCurrent: Bool

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "folder.fill")
                .font(.system(size: 9))
                .foregroundStyle(isCurrent ? Color.accentColor : .secondary)
            Text(title)
                .lineLimit(1)
                .truncationMode(.head)
                .foregroundStyle(isCurrent ? .primary : .secondary)
            Spacer(minLength: 4)
            Text("\(count)")
                .monospacedDigit()
                .foregroundStyle(.tertiary)
        }
        .font(.system(size: 11, weight: .semibold))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
        .help(title)
    }
}

private struct ThumbnailCell: View {
    @Environment(Viewer.self) private var viewer
    let url: URL
    let isSelected: Bool
    let revision: Int
    @State private var image: NSImage?
    @State private var hovering = false

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                Group {
                    if let image {
                        Image(nsImage: image)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                            .padding(3)
                            .overlay {
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(Color.accentColor, lineWidth: 2.5)
                                    .opacity(isSelected ? 1 : 0)
                            }
                            .transition(.opacity)
                    } else {
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(.white.opacity(0.05))
                            .padding(3)
                    }
                }
                .padding(4)
            }
            .opacity(isSelected || hovering ? 1 : 0.78)
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .help(url.lastPathComponent)
            .draggable(url)
            .contextMenu {
                Button("Copy") { viewer.copy(url) }
                Button("Show in Finder") { viewer.reveal(url) }
                Divider()
                Button("Rotate Left") { viewer.rotate(clockwise: false, url) }
                Button("Rotate Right") { viewer.rotate(clockwise: true, url) }
                Divider()
                Button("Move to Trash") { viewer.trash(url) }
            }
            .task(id: ThumbKey(url: url, revision: revision)) {
                if let hit = Thumbnails.shared.cached(url) {
                    image = hit.image
                    return
                }
                let loaded = await Thumbnails.shared.thumbnail(for: url)?.image
                withAnimation(.easeOut(duration: 0.15)) { image = loaded }
            }
    }
}

private struct ThumbKey: Hashable {
    let url: URL
    let revision: Int
}

// MARK: - Inspector

struct InspectorView: View {
    @Environment(Viewer.self) private var viewer
    @State private var meta: PhotoMetadata?

    var body: some View {
        Group {
            if viewer.current == nil {
                ContentUnavailableView("No Photo", systemImage: "photo")
            } else if let meta {
                Form {
                    Section("File") { rows(meta.file) }
                    if !meta.capture.isEmpty {
                        Section("Capture") { rows(meta.capture) }
                    }
                    if let c = meta.coordinate,
                       let maps = URL(string: "https://maps.apple.com/?ll=\(c.lat),\(c.lon)&q=Photo") {
                        Section { Link("Show in Maps", destination: maps) }
                    }
                }
                .formStyle(.grouped)
            } else {
                Color.clear
            }
        }
        .task(id: ThumbKey(url: viewer.current ?? URL(fileURLWithPath: "/"), revision: viewer.current.map { viewer.revisions[$0, default: 0] } ?? 0)) {
            guard let url = viewer.current else { return }
            meta = await Task.detached(priority: .utility) { PhotoMetadata.read(url) }.value
        }
    }

    @ViewBuilder
    private func rows(_ rows: [PhotoMetadata.Row]) -> some View {
        ForEach(rows) { row in
            LabeledContent(row.label) {
                Text(row.value)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.trailing)
            }
        }
    }
}
