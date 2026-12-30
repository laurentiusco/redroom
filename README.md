# Loupe

Loupe is a small, keyboard-driven photo viewer for macOS. Double-click a photo to flip through its folder, or open a directory to browse the whole tree. Nothing gets imported or copied into a library.

The signed `Loupe.app` bundle is 348 KB, including a multi-resolution icon, with no third-party runtime dependencies. Application logic is written in [Blood](https://github.com/anomalyco/blood), paired with a thin Objective-C host over AppKit and ImageIO.

## What it does

- Opens a single photo in its folder immediately while siblings scan in the background, or browses a folder tree grouped under sticky folder headers in the sidebar.
- Supports JPEG, PNG, HEIC, GIF (including animated GIFs), TIFF, WebP, AVIF, and camera RAW formats ImageIO can decode.
- Inspects dimensions, megapixels, file size, color profile, camera and lens metadata, exposure settings, and GPS coordinates with an Apple Maps link.
- Rotates supported files losslessly by updating the EXIF orientation tag atomically, moves files to Trash, and undoes either action with ⌘Z.
- Restores your last open folder and photo on launch, tracks File -> Open Recent, and reloads automatically when files are added or removed on disk.

## Installing

Download the latest Apple silicon build (`Loupe-*-macos-arm64.zip`) from [GitHub Releases](https://github.com/joshua-lawrence/loupe/releases/latest), unzip `Loupe.app`, and move it to `~/Applications`. Because the release bundle is ad-hoc signed, clear the browser quarantine flag before opening it:

```bash
xattr -dr com.apple.quarantine ~/Applications/Loupe.app
```

### Building from source

Loupe requires an Apple silicon Mac running macOS 15 or later, Xcode Command Line Tools, and [Blood 0.0.26](https://github.com/anomalyco/blood) (pinned in `package.blood`).

```bash
git clone https://github.com/joshua-lawrence/loupe.git
cd loupe
./build.sh
open build/Loupe.app
```

`./build.sh` compiles a size-optimized LTO release binary (`--opt z --lto full`), strips symbols, converts `Info.plist` to binary format, and ad-hoc signs `build/Loupe.app`.

To install into `~/Applications` and register the app with Launch Services:

```bash
./build.sh --install
```

This replaces any existing copy at `~/Applications/Loupe.app`.

To make Loupe the default viewer for common image formats and every camera RAW type ImageIO recognizes:

```bash
swift Support/set-default-app.swift ~/Applications/Loupe.app
```

To undo that later for any file type, open Get Info in Finder, pick another app under Open with, and click Change All.

## Opening photos

- Double-click a photo in Finder (once set as default) to open it and browse its siblings.
- Right-click a folder or selection in Finder and choose Quick Actions / Services -> Open in Loupe.
- Drop photos or folders onto the Dock icon or window, press ⌘O, or pass paths on the command line:

```bash
build/Loupe.app/Contents/MacOS/Loupe ~/Pictures/Trip
```

Opening a folder includes its subfolders by default (toggle with View -> Include Subfolders). Hidden directories and packages such as `.photoslibrary` bundles are skipped. Double-clicking a single photo opens only that photo's immediate folder.

## Controls

| Action | Keys / gesture |
| --- | --- |
| Next / previous photo | → ←, ↓ ↑, Page Down / Page Up, Space / ⇧Space, two-finger swipe, hover arrows |
| First / last photo | Home / End |
| Zoom in / out | ⌘= / ⌘−, mouse wheel, pinch, ⌘ + trackpad scroll |
| Zoom to fit / actual size | ⌘0 / ⌘1 (or 25%, 50%, 100%, 200%, 400% in the toolbar menu) |
| Toggle fit / zoomed view | Double-click or two-finger double-tap |
| Pan when zoomed | Drag or trackpad scroll |
| Toggle sidebar | ⌃⌘S |
| Show / hide info inspector | ⌘I |
| Full screen | F or ⌃⌘F (Esc exits) |
| Rotate left / right | ⌘L / ⌘R |
| Slideshow play / pause | P (Esc stops; 2s, 3s, 5s, 10s in Image -> Slide Duration) |
| Copy / Show in Finder | ⌘C / ⇧⌘R |
| Move to Trash | ⌘⌫ |
| Undo trash or rotate | ⌘Z |
| Context menu (Copy, Open With, Rotate, Trash) | Right-click the photo or a sidebar thumbnail |
| Drag into another app | Drag a thumbnail from the sidebar |

## Performance and size

Measured on an Apple silicon Mac against a 10,000-photo folder tree (20 subfolders plus 1,000 non-image files) and a flat 10,000-photo directory:

| Metric | Result |
| --- | --- |
| Signed `Loupe.app` bundle | 348 KB (301 KB arm64 binary, 44 KB icon, 850 B binary `Info.plist`) |
| Opening one photo in a 10,000-photo folder | 29 ms to pixels on screen |
| Scanning and sorting 10,000 photos | ~52 ms end to end (~2 ms to re-sort by name) |
| Full-resolution 12 MP decode | ~20 ms JPEG, ~25 ms PNG |

How it stays small and fast:

- **Binary FFI framing, no JSON.** Folder scans, path lists, and EXIF metadata cross between Objective-C and Blood as packed little-endian byte buffers and NUL-delimited UTF-8 slices. Skipping JSON cuts scan transfer overhead and drops the JSON runtime and float parsers from the executable.
- **Extension-cached directory scans.** `loupe_scan` caches `UTType` image conformance per lowercase extension instead of querying Launch Services for every file, falling back to content-type and ImageIO sniffing only for extensionless or unknown files.
- **Pure-Blood ASCII natural sort.** Filename sorting runs directly on UTF-8 bytes in Blood using Finder's ordering rules and falls back to `localizedStandardCompare:` only for non-ASCII names, rare punctuation, or exact ties.
- **Immediate first-photo decode.** Opening a single photo (or restoring your last session) seeds that photo and starts decoding right away instead of waiting for the folder scan to finish.
- **Isolated, cancellable decode queues.** Full-resolution decodes run on a `UserInteractive` queue so sidebar thumbnail floods never stall the photo on screen. Recycled sidebar cells cancel off-screen thumbnail work, and moving on cancels stale prefetch decodes.
- **Adaptive key-repeat loading.** Single selections start full-resolution decoding immediately. Rapid navigation (< 70 ms between steps, such as holding an arrow key) shows thumbnails and waits 45 ms before queuing a full decode.
- **Compressed icon asset.** `Support/AppIcon.icns` stores 6 unique resolutions (32, 64, 128, 256, 512, and 1024 px, no duplicate 256 or 512 chunks) quantized to 8-bit indexed RGBA PNGs (`PLTE` + `tRNS`) and packed with Zopfli, reaching 56.7 dB PSNR against the 32-bit render.

## Architecture and tests

- `src/main.blood` holds the viewer state in a thread-pinned `std.hot` box and dispatches events from AppKit.
- `src/viewer.blood` handles opening, session restoration, folder refreshes, slideshows, rotation, Trash, and undo.
- `src/album.blood` decodes binary scan payloads, groups subfolders, and runs natural and date sorting.
- `src/loading.blood` tracks selection tickets, adaptive full-decode scheduling, and directional neighbor prefetching.
- `src/canvas.blood`, `src/menus.blood`, and `src/inspector.blood` implement zoom math, EXIF orientation transitions, menu/toolbar tables, and metadata formatting.
- `src/platform.blood` declares the C FFI boundary. `macos/` implements the AppKit window, scroll canvas, sidebar table, ImageIO decoders, FSEvents watcher, and file operations.
- `Support/make-icon.swift` regenerates `Support/AppIcon.icns` (or a standalone PNG). `Support/set-default-app.swift` registers Loupe as the default photo handler. Neither is needed for normal builds.

Run the test suite and linter:

```bash
blood test        # 18 unit tests covering album sorting, binary codecs, zoom, loading, and metadata
blood lint        # static checks on Blood sources
./Tests/smoke.sh  # builds an isolated AppKit window and tests navigation, EXIF, rotate/trash undo, and refreshes
```
