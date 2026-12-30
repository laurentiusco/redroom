# Loupe

Loupe is a keyboard-driven photo viewer for macOS. Open a single image to browse its siblings, or open a folder to explore its entire tree. There’s no import step or catalog to maintain.

- Browse with arrow keys, trackpad swipes, or a thumbnail sidebar grouped by folder.
- Inspect EXIF data, camera settings, color profiles, and GPS coordinates.
- Rotate supported photos without recompressing them, undo edits, and restore files from the Trash.
- Start a slideshow, share a photo, or reveal it in Finder.

Built with [Blood](https://github.com/anomalyco/blood), AppKit, and ImageIO. Loupe has no third-party runtime dependencies.

## Build

You’ll need an Apple silicon Mac running macOS 15 or later, Xcode Command Line Tools, and [Blood 0.0.26](https://github.com/anomalyco/blood). The package pins the compiler version.

```bash
git clone https://github.com/joshua-lawrence/loupe.git
cd loupe
./build.sh
open build/Loupe.app
```

The script builds a locally signed app. To install a copy in `~/Applications`, run `./build.sh --install`. This replaces any existing Loupe installation in that folder.

## Tests

```bash
blood test            # run the Blood tests
./Tests/smoke.sh      # exercise an isolated AppKit window with temporary images
```

## Opening photos

Pass a photo, folder, or selection directly to `build/Loupe.app/Contents/MacOS/Loupe`, or press ⌘O in the app.

To make an installed copy the default for photos (JPEG, PNG, HEIC, GIF, TIFF, WebP, AVIF and camera RAW), run the optional helper.

```bash
swift Support/set-default-app.swift ~/Applications/Loupe.app
```

Open photos by double-clicking them in Finder. For folders (or any selection), right-click → Quick Actions/Services → **Open in Loupe**, drop them on the Dock icon or window, or press ⌘O.

## Controls

| Action | Keys / gesture |
| --- | --- |
| Next / previous photo | → ← (also ↓ ↑, Space / ⇧Space, two-finger swipe, hover arrows) |
| First / last photo | Home / End |
| Zoom in / out | ⌘= / ⌘−, mouse wheel, pinch, ⌘ + trackpad scroll |
| Zoom to fit / actual size | ⌘0 / ⌘1 |
| Toggle fit ↔ closer view | Double-click (or two-finger double-tap) |
| Pan when zoomed | Drag, or scroll on the trackpad |
| Sidebar | ⌃⌘S |
| Info (EXIF, size, location) | ⌘I |
| Full screen | F (Esc exits) |
| Rotate left / right (lossless where supported, saved to the file) | ⌘L / ⌘R |
| Slideshow play / pause | P (Esc stops), duration in Image menu |
| Copy / Show in Finder | ⌘C / ⇧⌘R |
| Move to Trash | ⌘⌫ |
| Undo trash or rotate | ⌘Z |
| Copy, Open With, rotate, trash | Right-click photo or thumbnail |
| Drag a photo into another app | Drag its thumbnail |

Opening a folder includes its subfolders (View → Include Subfolders to turn off), grouped in the sidebar under pinned folder headers. Hidden folders and packages such as a Photos library are skipped. Double-clicking a single photo shows just its own folder.

Loupe reopens where you left off, keeps File → Open Recent, and picks up photos added to or removed from the folder while it's open.

## Implementation

- `src/main.blood` owns the viewer state and dispatches commands. `viewer.blood` manages opening, session restoration, folder refreshes, slideshows and undo.
- `src/album.blood` groups and sorts photos. `loading.blood` coordinates previews, full decodes and prefetching. `canvas.blood`, `menus.blood` and `inspector.blood` define the viewing controls and metadata presentation.
- `src/platform.blood` declares the native interface. `macos/` implements the AppKit views, ImageIO decoding, macOS file operations, FSEvents and Finder integration. Callbacks enter Blood on the main thread.
- `Tests/smoke.sh` builds a temporary test executable. It uses a private window and redirects Trash to a temporary directory. The test checks navigation, metadata, file edits and undo, recursive browsing, folder refreshes and competing opens.

The default build and tests use the existing `Support/AppIcon.icns` asset and require no Swift compilation. The optional icon generator and default-app helper in `Support/` still use Swift.
