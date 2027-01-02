import SwiftUI
import AppKit

@main
struct LoupeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var viewer = Viewer.shared

    var body: some Scene {
        Window("Loupe", id: "main") {
            ContentView()
                .environment(viewer)
                .frame(minWidth: 640, minHeight: 420)
                .preferredColorScheme(.dark)
        }
        .defaultSize(width: 1280, height: 840)
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands { LoupeCommands(viewer: viewer) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var keyMonitor: Any?
    private let services = ServiceProvider()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSWindow.allowsAutomaticWindowTabbing = false
        NSApp.servicesProvider = services
        NSUpdateDynamicServices()

        // Allow `Loupe.app/Contents/MacOS/Loupe <file-or-folder>` from the command line.
        let paths = CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-") }
        let urls = paths
            .map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        if !urls.isEmpty {
            Viewer.shared.open(urls)
        } else {
            // Launch-time Finder opens arrive before this point; only restore if none did.
            if Viewer.shared.items.isEmpty { Viewer.shared.restoreLastSession() }
        }

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            MainActor.assumeIsolated { KeyRouter.handle(event) } ? nil : event
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        Viewer.shared.open(urls)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// Backs the Finder right-click "Open in Loupe" service (folders and images).
final class ServiceProvider: NSObject {
    @objc func openInLoupe(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = pboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        guard !urls.isEmpty else { return }
        MainActor.assumeIsolated {
            Viewer.shared.open(urls)
            NSApp.activate()
        }
    }
}

/// Plain (unmodified) keys that drive navigation. Handled before the responder chain
/// so the sidebar scroll view can never swallow arrow keys.
@MainActor
enum KeyRouter {
    static func handle(_ event: NSEvent) -> Bool {
        if event.window?.firstResponder is NSTextView { return false }
        if event.window?.attachedSheet != nil { return false }
        let mods = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting([.numericPad, .function, .capsLock])
        let viewer = Viewer.shared

        switch (event.keyCode, mods) {
        case (123, []), (126, []), (116, []):   // ←  ↑  page up
            viewer.previous()
        case (124, []), (125, []), (121, []):   // →  ↓  page down
            viewer.next()
        case (49, []):                          // space
            viewer.next()
        case (49, .shift):
            viewer.previous()
        case (115, []):                         // home
            viewer.first()
        case (119, []):                         // end
            viewer.last()
        case (3, []):                           // F
            event.window?.toggleFullScreen(nil)
        case (35, []):                          // P
            viewer.toggleSlideshow()
        case (53, []):                          // esc
            if viewer.isPlaying {
                viewer.stopSlideshow()
            } else if let window = event.window, window.styleMask.contains(.fullScreen) {
                window.toggleFullScreen(nil)
            } else {
                return false
            }
        case (24, [.command, .shift]):          // ⌘+ (shifted =)
            viewer.canvas.zoomIn()
        default:
            return false
        }
        return true
    }
}

struct LoupeCommands: Commands {
    let viewer: Viewer

    var body: some Commands {
        SidebarCommands()

        CommandGroup(replacing: .newItem) {
            Button("Open…") { viewer.presentOpenPanel() }
                .keyboardShortcut("o")
        }

        CommandGroup(after: .newItem) {
            Menu("Open Recent") {
                ForEach(viewer.recents, id: \.self) { url in
                    Button(url.lastPathComponent) { viewer.open([url]) }
                }
                if !viewer.recents.isEmpty { Divider() }
                Button("Clear Menu") { viewer.clearRecents() }
                    .disabled(viewer.recents.isEmpty)
            }
            Divider()
            Button("Show in Finder") { viewer.reveal() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(viewer.current == nil)
            Button("Move to Trash") { viewer.trash() }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(viewer.current == nil)
        }

        CommandGroup(replacing: .undoRedo) {
            Button(viewer.undoTitle ?? "Undo") { viewer.undo() }
                .keyboardShortcut("z")
                .disabled(viewer.undoTitle == nil)
        }

        CommandGroup(replacing: .pasteboard) {
            Button("Copy") { viewer.copy() }
                .keyboardShortcut("c")
                .disabled(viewer.current == nil)
        }

        CommandGroup(after: .toolbar) {
            Button("Zoom In") { viewer.canvas.zoomIn() }
                .keyboardShortcut("=")
            Button("Zoom Out") { viewer.canvas.zoomOut() }
                .keyboardShortcut("-")
            Button("Zoom to Fit") { viewer.canvas.fit() }
                .keyboardShortcut("0")
            Button("Actual Size") { viewer.canvas.actualSize() }
                .keyboardShortcut("1")
            Divider()
            Button(viewer.showInspector ? "Hide Info" : "Show Info") { viewer.showInspector.toggle() }
                .keyboardShortcut("i")
            Toggle("Include Subfolders", isOn: Binding(get: { viewer.includeSubfolders }, set: { viewer.includeSubfolders = $0 }))
            Picker("Sort By", selection: Binding(get: { viewer.sortOrder }, set: { viewer.sortOrder = $0 })) {
                ForEach(PhotoSort.allCases) { Text($0.title).tag($0) }
            }
            Divider()
        }

        CommandMenu("Image") {
            Button("Rotate Left") { viewer.rotate(clockwise: false) }
                .keyboardShortcut("l")
                .disabled(viewer.current == nil)
            Button("Rotate Right") { viewer.rotate(clockwise: true) }
                .keyboardShortcut("r")
                .disabled(viewer.current == nil)
            Divider()
            Button(viewer.isPlaying ? "Pause Slideshow" : "Play Slideshow") { viewer.toggleSlideshow() }
                .keyboardShortcut("p", modifiers: [])
                .disabled(viewer.items.count < 2)
            Picker("Slide Duration", selection: Binding(get: { viewer.slideshowInterval }, set: { viewer.slideshowInterval = $0 })) {
                ForEach([2.0, 3, 5, 10], id: \.self) { Text("\(Int($0)) seconds").tag($0) }
            }
        }

        CommandMenu("Go") {
            Button("Previous Photo") { viewer.previous() }
                .keyboardShortcut(.leftArrow, modifiers: [])
            Button("Next Photo") { viewer.next() }
                .keyboardShortcut(.rightArrow, modifiers: [])
            Divider()
            Button("First Photo") { viewer.first() }
                .keyboardShortcut(.home, modifiers: [])
            Button("Last Photo") { viewer.last() }
                .keyboardShortcut(.end, modifiers: [])
        }
    }
}
