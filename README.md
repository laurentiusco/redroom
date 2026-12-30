<div align="center">

<img src="Support/icon.png" width="128" height="128" alt="Loupe app icon" />

# Loupe

**A 364 KB native macOS photo viewer written in [Blood](https://github.com/anomalyco/blood).**

Open any photo to browse its folder, open a directory to browse the whole tree, or open your Apple Photos library.<br />
No catalog, no import step, no third-party runtime dependencies.

[Download v1.1.0 (macOS 15+, Apple silicon)](https://github.com/laurentiusco/loupe/releases/latest) · [Why Loupe](#why-loupe) · [Built with Blood](#built-with-blood) · [Performance](#performance-and-size) · [Controls](#controls)

</div>

---

macOS still has no great built-in way to flip through a folder of photos. Preview opens only the single file you clicked. Quick Look vanishes the moment you click away and cannot zoom, pan, or inspect EXIF data. Apple Photos wants to import everything into a managed library.

Loupe opens photos straight from disk and gets out of the way. Double-click one image in a 10,000-photo folder and it is on screen in 29 ms while the rest of the folder scans in the background. When you do want to browse your Apple Photos library (including iCloud Photos and your albums), press `⇧⌘P` or open `File -> Photos Library`; Loupe never touches Photos or asks for permission unless you open it.

The entire signed `.app` bundle, icon included, is 364 KB.

## Why Loupe

| | Loupe | Preview | Quick Look | Apple Photos |
| --- | --- | --- | --- | --- |
| Click one photo, arrow through the folder | Yes | No | Sort of (loses focus easily) | No |
| Recursive subfolder browsing with sticky headers | Yes | No | No | Only via import |
| Direct Apple Photos & iCloud library browsing | Yes (opt-in) | No | No | Yes |
| No library or import step for files on disk | Yes | Yes | Yes | No |
| Trackpad pinch, smart zoom, pan, and 1:1 Retina pixels | Yes | Partial | No | Yes |
| Lossless EXIF rotation with Trash + rotate undo (`⌘Z`) | Yes | Re-encodes some formats | No | Library-only |
| EXIF, camera, lens, color profile, and Apple Maps GPS | Yes | Separate modal window | No | Yes |
| Full-res RAW, HEIC, AVIF, WebP, animated GIF | Yes | Yes | Limited | Library-only |
| Live reload when files or Photos library change | Yes | No | N/A | Library-only |
| Bundle size | **364 KB** | System app | System app | System app |

Unlike Electron or cross-platform Qt photo viewers that ship 80 to 200 MB runtimes and feel slightly foreign on a Mac trackpad, Loupe talks directly to AppKit, ImageIO, and PhotoKit. Every gesture (pinch-to-zoom, two-finger double-tap, horizontal swipe between photos, inertial pan) behaves like a native macOS app because it is one.

## Built with Blood

Loupe's application logic is written in [Blood](https://github.com/anomalyco/blood) (`0.0.27`), a compiled systems language with explicit ownership, algebraic effect tracking, and direct C FFI, paired with a thin Objective-C host over AppKit, ImageIO, and PhotoKit.

Why Blood works well for a native desktop app:

- **Tiny ahead-of-time arm64 binary.** No garbage collector, no runtime VM, and no bundled frameworks. Compiling with `--opt z --lto full` puts the entire application, Blood runtime, and Objective-C bridge into 164 KB of `__TEXT.__text` machine code (319 KB signed executable).
- **Explicit OS boundary (`needs { Mac }`).** Every platform interaction (AppKit views, ImageIO decoding, PhotoKit, FSEvents, Finder operations, preferences) is declared in one 30-line `extern service Mac` block in `src/platform.blood`. Album grouping, natural sorting, zoom math, loading state machines, and EXIF formatting stay isolated in pure Blood and run in `blood test` without launching a window.
- **Direct C ABI and zero-copy slices.** `@repr(C)` structs (`Lens`) and borrowed `[u8]` slices cross straight between Blood and Objective-C. Folder scans, Photos library fetches, path lists, and EXIF records travel as packed little-endian binary buffers instead of JSON, cutting transfer latency and removing JSON and float-parsing code from the executable.
- **Memory safety without runtime overhead.** Ownership checks happen at compile time, and AppKit callbacks re-enter Blood through a thread-pinned `std.hot` box so viewer state is never aliased or borrowed across stack frames.

## Performance and size

Measured on an Apple silicon Mac against a 10,000-photo folder tree (20 subfolders plus 1,000 non-image files) and a flat 10,000-photo directory:

| Metric | Result |
| --- | --- |
| Signed `Loupe.app` bundle | **364 KB** (319 KB arm64 binary, 44 KB icon, 965 B binary `Info.plist`) |
| Open 1 photo in a 10,000-photo folder | **29 ms** to pixels on screen |
| Scan and sort 10,000 photos | **~52 ms** end to end (~2 ms to re-sort by name) |
| Full-resolution 12 MP decode | **~20 ms** JPEG, **~25 ms** PNG |

How it stays small and fast:

- **Immediate first-photo decode.** Opening a single photo (or restoring your last session) seeds that photo and starts decoding right away instead of waiting for the folder scan to finish.
- **Extension-cached directory scans.** `loupe_scan` caches `UTType` image conformance per lowercase extension instead of hitting Launch Services for every file, falling back to content-type and ImageIO sniffing only for extensionless or unrecognized files.
- **Pure-Blood ASCII natural sort.** Filename sorting runs directly on UTF-8 bytes in Blood following Finder's ordering rules and falls back to `localizedStandardCompare:` only for non-ASCII names, rare punctuation, or exact ties.
- **Isolated, cancellable decode queues.** Full-resolution decodes run on a `UserInteractive` queue so fast sidebar scrolling never stalls the active photo. Recycled sidebar cells cancel off-screen thumbnail decodes, and moving on cancels stale prefetch work.
- **Direct upright ImageIO decoding.** Upright full-resolution images decode through `CGImageSourceCreateImageAtIndex` instead of ImageIO's thumbnail transform path, cutting full-res JPEG decode time by ~40%.
- **Adaptive key-repeat loading.** Deliberate clicks and steps start full-resolution decoding with zero delay. Rapid stepping (< 70 ms between steps, such as holding an arrow key) flips through cached thumbnails and waits 45 ms before queuing a full decode.
- **Compressed multi-resolution icon.** `Support/AppIcon.icns` packs 6 unique resolutions (32, 64, 128, 256, 512, and 1024 px, with no duplicate 256 or 512 chunks) as 8-bit indexed RGBA PNGs (`PLTE` + full 8-bit `tRNS` alpha) compressed with Zopfli, reaching 56.7 dB PSNR against the 32-bit render at 44 KB total.

## Install

Requires an Apple silicon Mac running macOS 15 or later.

### Download a release

1. Download `Loupe-*-macos-arm64.zip` from [GitHub Releases](https://github.com/laurentiusco/loupe/releases/latest).
2. Unzip `Loupe.app` and move it to `~/Applications`.
3. Because the release is ad-hoc signed, clear the browser quarantine attribute before opening it:

```bash
xattr -dr com.apple.quarantine ~/Applications/Loupe.app
```

### Build from source

Install Xcode Command Line Tools and [Blood 0.0.27](https://github.com/anomalyco/blood) (pinned in `package.blood`), then build:

```bash
git clone https://github.com/laurentiusco/loupe.git
cd loupe
./build.sh
open build/Loupe.app
```

`./build.sh` compiles with `--opt z --lto full`, strips symbols, converts `Info.plist` to binary format, and ad-hoc signs `build/Loupe.app`. Pass `--install` to copy the app into `~/Applications` and register it with Launch Services:

```bash
./build.sh --install
```

### Set Loupe as your default photo viewer

To register an installed copy as the default handler for JPEG, PNG, HEIC, GIF, TIFF, WebP, AVIF, and every camera RAW format ImageIO supports:

```bash
swift Support/set-default-app.swift ~/Applications/Loupe.app
```

To revert any file type later, open Get Info in Finder, pick another app under Open with, and click Change All.

## Opening photos

- **Files and folders on disk:** Double-click any photo in Finder to browse its siblings, right-click a folder or selection and choose Quick Actions / Services -> Open in Loupe, drop items on the Dock icon or window, press `⌘O`, or pass paths from the terminal:

```bash
~/Applications/Loupe.app/Contents/MacOS/Loupe ~/Pictures/Trip
```

- **Apple Photos library:** Press `⇧⌘P`, open `File -> Photos Library` (All Photos, Favorites, Screenshots, or any album), click **Photos Library** on the start screen, or drop a `.photoslibrary` bundle onto the window. All Photos, Favorites, and Screenshots group newest-first under sticky month headers (`December 2026`, `November 2026`), fetch iCloud-optimized originals on demand, and update live when your library changes.

Opening a disk folder includes its subfolders by default (toggle with View -> Include Subfolders). Hidden directories and packages are skipped, and double-clicking a single photo opens only its immediate folder.

Loupe remembers where you left off, keeps File -> Open Recent for folders on disk, and watches open folders via FSEvents.

## Controls

| Action | Keys / gesture |
| --- | --- |
| Next / previous photo | → ←, ↓ ↑, Page Down / Page Up, Space / ⇧Space, two-finger swipe, hover arrows |
| First / last photo | Home / End |
| Open Photos Library | ⇧⌘P (or File -> Photos Library for Favorites, Screenshots, and albums) |
| Zoom in / out | ⌘= / ⌘−, mouse wheel, pinch, ⌘ + trackpad scroll |
| Zoom to fit / actual size | ⌘0 / ⌘1 (or 25%, 50%, 100%, 200%, 400% in the toolbar menu) |
| Toggle fit / zoomed view | Double-click or two-finger double-tap |
| Pan when zoomed | Drag or trackpad scroll |
| Toggle sidebar | ⌃⌘S |
| Show / hide info inspector | ⌘I |
| Full screen | F or ⌃⌘F (Esc exits) |
| Rotate left / right (lossless, disk files) | ⌘L / ⌘R |
| Slideshow play / pause | P (Esc stops; 2s, 3s, 5s, 10s in Image -> Slide Duration) |
| Copy / Show in Finder | ⌘C / ⇧⌘R |
| Move to Trash / Delete from Photos | ⌘⌫ |
| Undo trash or rotate (disk files) | ⌘Z |
| Context menu (Copy, Open With, Rotate, Trash) | Right-click the photo or a sidebar thumbnail |
| Drag into another app (disk files) | Drag a thumbnail from the sidebar |

## Architecture and tests

- `src/main.blood` owns the viewer state in a thread-pinned `std.hot` box and dispatches AppKit events.
- `src/viewer.blood` manages opening, Photos library sources, session restoration, folder refreshes, slideshows, rotation, Trash, and undo.
- `src/album.blood` decodes binary scan buffers, groups subfolders or Photos months, and implements natural and date sorting.
- `src/loading.blood` manages selection tickets, adaptive full-decode timing, and directional neighbor prefetching.
- `src/canvas.blood`, `src/menus.blood`, and `src/inspector.blood` handle zoom math, EXIF orientation transitions, menu/toolbar tables, and metadata formatting.
- `src/platform.blood` declares the C FFI interface. `macos/` implements the AppKit window, zoom canvas, sidebar table, ImageIO decoders, PhotoKit bridge (`macos/Photos.m`), FSEvents watcher, and file operations.
- `Support/make-icon.swift` regenerates `Support/AppIcon.icns` (or a standalone PNG). `Support/set-default-app.swift` registers Loupe as the default photo handler. Neither runs during normal builds.

Run the test suite and linter:

```bash
blood test        # 19 unit tests covering sorting, Photos grouping, binary codecs, zoom, loading, and metadata
blood lint        # static checks on Blood sources
./Tests/smoke.sh  # exercises an isolated AppKit window with temporary images and redirected Trash
```
