<div align="center">

<img src="Support/icon.png" width="128" height="128" alt="Loupe app icon" />

# Loupe

**A 456 KB native macOS photo viewer written in [Blood](https://github.com/anomalyco/blood).**

Open any photo to browse its folder, open a directory to browse the whole tree, or browse your Apple Photos library.<br />
Signed, Apple notarized, no catalog, no third-party runtime dependencies.

[Download v1.2.0 (macOS 15+, Apple silicon)](https://github.com/laurentiusco/loupe/releases/latest) · [Install with Homebrew](#install) · [Why Loupe](#why-loupe) · [Built with Blood](#built-with-blood) · [Controls](#controls)

</div>

---

macOS still has no great built-in way to flip through a folder of photos. Preview opens only the single file you clicked. Quick Look vanishes the moment you click away and cannot zoom, pan, or inspect EXIF data. Apple Photos wants to import everything into a managed library.

Loupe opens photos and videos straight from disk and gets out of the way. Double-click one image in a 10,000-photo folder and it is on screen in 29 ms while the rest of the folder scans in the background. Press `G` for a contact-sheet grid, `⌘F` to filter instantly across filenames and folders, `⇧⌘L` to lock zoom while comparing burst shots, or `⇧⌘P` to browse your Apple Photos library (including iCloud Photos, Live Photos, and albums) without ever touching Photos unless you ask.

The signed, Apple-notarized `Loupe.app` bundle is 456 KB (223 KB zipped).

## Why Loupe

| | Loupe | Preview | Quick Look | Apple Photos |
| --- | --- | --- | --- | --- |
| Click one photo, arrow through the folder | Yes | No | Loses focus easily | No |
| Contact-sheet grid (`G`) & instant filter (`⌘F`) | Yes | No | No | Library-only |
| Recursive subfolders with sticky headers | Yes | No | No | Only via import |
| Direct Apple Photos, iCloud & Live Photos | Yes (opt-in) | No | No | Yes |
| Lock zoom & pan across burst shots (`⇧⌘L`) | Yes | No | No | No |
| HDR / EDR on XDR displays | Yes | Yes | Yes | Yes |
| Canvas backgrounds & transparency checkerboard (`B`) | Yes | No | No | No |
| EXIF, RGB histogram, exposure HUD (`H`), Apple Maps GPS | Yes | Separate modal | No | Partial |
| Lossless EXIF rotate (`⌘L`/`⌘R`), Trash & undo (`⌘Z`) | Yes | Re-encodes some formats | No | Library-only |
| RAW, HEIC, AVIF, animated WebP/APNG/GIF, video | Yes | Partial | Limited | Library-only |
| Multi-window (`⌘N`) & live folder reload | Yes | Partial | N/A | No |
| Signed & notarized bundle size | **456 KB** | System app | System app | System app |

Unlike Electron or cross-platform Qt viewers that ship 80 to 200 MB runtimes and feel slightly off on a Mac trackpad, Loupe talks directly to AppKit, ImageIO, AVKit, and PhotoKit. Every gesture (pinch-to-zoom, two-finger double-tap, horizontal swipe between photos, inertial pan) behaves like a native macOS app because it is one.

## Install

Requires an Apple silicon Mac running macOS 15 or later. Releases are Developer ID signed and Apple notarized.

### Homebrew

```bash
brew install --cask laurentiusco/tap/loupe
```

### Direct download

Download `Loupe-1.2.0-macos-arm64.zip` from [GitHub Releases](https://github.com/laurentiusco/loupe/releases/latest), unzip `Loupe.app`, and drag it to `Applications`.

### Build from source

Install Xcode Command Line Tools and [Blood 0.0.27](https://github.com/anomalyco/blood) (pinned in `package.blood`), then build:

```bash
git clone https://github.com/laurentiusco/loupe.git
cd loupe
./build.sh
open build/Loupe.app
```

`./build.sh` compiles with `--opt z --lto full`, strips symbols, converts `Info.plist` to binary format, and signs `build/Loupe.app`. Pass `--install` to copy into `~/Applications` and register with Launch Services. Release builds also support Developer ID signing and Apple notarization:

```bash
SIGN_IDENTITY="Developer ID Application: ..." ./build.sh --notarize [keychain-profile] --install
```

### Set Loupe as your default photo viewer

To register an installed copy as the default handler for JPEG, PNG, HEIC, GIF, TIFF, WebP, AVIF, and every camera RAW format ImageIO supports:

```bash
swift Support/set-default-app.swift /Applications/Loupe.app
```

(Use `~/Applications/Loupe.app` if installed with `./build.sh --install`.) To revert any file type later, open Get Info in Finder, pick another app under Open with, and click Change All.

## Built with Blood

Loupe's application logic is written in [Blood](https://github.com/anomalyco/blood) (`0.0.27`), a compiled systems language with explicit ownership, algebraic effect tracking, and direct C FFI, paired with a thin Objective-C host over AppKit, ImageIO, AVKit, and PhotoKit.

- **Tiny ahead-of-time arm64 binary.** No garbage collector, no runtime VM, and no bundled frameworks. Compiling with `--opt z --lto full` keeps the entire notarized bundle at 456 KB.
- **Explicit OS boundary (`needs { Mac }`).** Every platform interaction (AppKit views, ImageIO decoding, PhotoKit, AVKit, FSEvents, Finder operations, preferences) lives behind one compact `extern service Mac` interface in `src/platform.blood`. Album grouping, natural sorting, filtering, zoom math, loading tickets, and EXIF formatting stay pure and unit-tested without launching a window.
- **Direct C ABI and zero-copy slices.** `@repr(C)` structs (`Lens`) and borrowed `[u8]` slices cross straight between Blood and Objective-C. Folder scans, Photos library fetches, path lists, and EXIF metadata travel as packed little-endian byte buffers instead of JSON.
- **Multi-window safety without runtime overhead.** Each window owns an isolated Blood `Viewer` inside a thread-pinned `std.hot` box, so independent windows, folders, filters, and slideshows share one lightweight process with zero aliased mutable state.

## Performance and size

Measured on an Apple silicon Mac against a 10,000-photo folder tree (20 subfolders plus 1,000 non-image files) and a flat 10,000-photo directory:

| Metric | Result |
| --- | --- |
| Signed & notarized `Loupe.app` bundle | **456 KB** (223 KB zip download) |
| Open 1 photo in a 10,000-photo folder | **29 ms** to pixels on screen |
| Scan and sort 10,000 photos | **~52 ms** end to end (~2 ms to re-sort by name) |
| Full-resolution 12 MP decode | **~20 ms** JPEG, **~25 ms** PNG |

How it stays fast:

- **Immediate first-photo decode.** Opening a single photo (or restoring your last session) seeds that photo and starts decoding immediately instead of waiting for the folder scan to finish.
- **Extension-cached directory scans.** `loupe_scan` caches `UTType` conformance per lowercase extension instead of hitting Launch Services for every file, falling back to content-type and ImageIO sniffing only for extensionless or unrecognized files.
- **Pure-Blood ASCII natural sort.** Filename sorting runs directly on UTF-8 bytes in Blood following Finder's ordering rules and falls back to `localizedStandardCompare:` only for non-ASCII names, rare punctuation, or exact ties.
- **Isolated, cancellable decode queues.** Full-resolution decodes run on a `UserInteractive` queue so fast sidebar or grid scrolling never stalls the active photo. Recycled sidebar and grid cells cancel off-screen thumbnail decodes, and stepping past a photo cancels stale prefetch work.
- **Direct HDR ImageIO decoding.** Upright full-resolution images decode through `CGImageSourceCreateImageAtIndex` with `kCGImageSourceDecodeToHDR`, avoiding ImageIO's thumbnail resampler while preserving Apple Gain Map and PQ/HLG HDR on XDR displays.
- **Adaptive key-repeat loading.** Deliberate clicks and steps start full-resolution decoding with zero delay. Rapid stepping (< 70 ms between steps, such as holding an arrow key) flips through cached thumbnails and waits 45 ms before queuing a full decode.
- **Compressed multi-resolution icon.** `Support/AppIcon.icns` packs 6 unique resolutions (32, 64, 128, 256, 512, and 1024 px) as 8-bit indexed RGBA PNGs (`PLTE` + full 8-bit `tRNS` alpha) compressed with Zopfli, reaching 56.7 dB PSNR at 44 KB total.

## Opening photos

- **Files and folders on disk:** Double-click any photo or video in Finder to browse its siblings, right-click a folder or selection and choose Quick Actions / Services -> Open in Loupe, drop items on the Dock icon or window, press `⌘O`, or pass paths from the terminal:

```bash
/Applications/Loupe.app/Contents/MacOS/Loupe ~/Pictures/Trip
```

- **Apple Photos library:** Press `⇧⌘P`, open `File -> Photos Library` (All Photos, Favorites, Screenshots, or any album), click **Photos Library** on the start screen, or drop a `.photoslibrary` bundle onto the window. All Photos, Favorites, and Screenshots group newest-first under sticky month headers (`December 2026`, `November 2026`), fetch iCloud originals on demand, play Live Photos and videos inline, toggle Favorites with `.`, and refresh live via PhotoKit.

Opening a disk folder includes its subfolders by default (toggle with View -> Include Subfolders). Loupe remembers window size and position, sidebar state, background preference, sort order, and your last open folder/photo.

## Controls

| Action | Keys / gesture |
| --- | --- |
| Next / previous photo | → ←, ↓ ↑, Page Down / Page Up, Space / ⇧Space, two-finger swipe, hover arrows |
| First / last photo | Home / End |
| Contact-sheet Grid View | G (arrows move, Return opens, Esc exits, ⌘=/⌘− resizes tiles) |
| Instant search / filter | ⌘F (multi-term match across names, folders, extensions, months; Esc clears) |
| Open Photos Library | ⇧⌘P (or File -> Photos Library for Favorites, Screenshots, and albums) |
| New Window | ⌘N |
| Zoom in / out | ⌘= / ⌘−, mouse wheel, pinch, ⌘ + trackpad scroll |
| Zoom to fit / actual size | ⌘0 / ⌘1 (or 25%, 50%, 100%, 200%, 400% in the toolbar menu) |
| Toggle fit / zoomed view | Double-click or two-finger double-tap |
| Lock zoom & pan across photos | ⇧⌘L |
| Pan when zoomed | Drag or trackpad scroll |
| Toggle sidebar | ⌃⌘S |
| Info inspector & RGB histogram | ⌘I |
| Exposure HUD overlay | H |
| Cycle canvas background (Dark / Black / Light / Checkerboard) | B |
| Full screen | F or ⌃⌘F (Esc exits) |
| Rotate left / right (lossless, disk files) | ⌘L / ⌘R |
| Favorite / unfavorite (Photos Library) | . |
| Slideshow play / pause | P (Esc stops; 2s, 3s, 5s, 10s in Image -> Slide Duration) |
| Rename / Copy to Folder / Move to Folder (disk files) | ⇧⌘E / File menu / right-click |
| Copy / Show in Finder / Print | ⌘C / ⇧⌘R / ⌘P |
| Move to Trash / Delete from Photos | ⌘⌫ |
| Undo trash or rotate (disk files) | ⌘Z |
| Context menu | Right-click the photo, sidebar thumbnail, or grid tile |
| Drag into another app (disk files) | Drag a thumbnail from the sidebar |

## Architecture and tests

- `src/main.blood` manages per-window Blood `Viewer` handles (`loupe_new_viewer` / `loupe_drop_viewer`) and dispatches AppKit events.
- `src/viewer.blood` handles opening, Photos library sources, filtering, session restoration, folder refreshes, slideshows, rotation, rename, Trash, and undo.
- `src/album.blood` decodes binary scan buffers, groups subfolders or Photos months, filters multi-term search queries, and runs natural and date sorting.
- `src/loading.blood` manages selection tickets, adaptive full-decode timing, and directional neighbor prefetching.
- `src/canvas.blood`, `src/menus.blood`, and `src/inspector.blood` handle zoom math, EXIF orientation transitions, menu/toolbar tables, HUD formatting, and metadata presentation.
- `src/platform.blood` declares the C FFI interface. `macos/` implements the multi-window AppKit host, HDR/animated/video canvas (`Canvas.m`), contact-sheet grid (`Grid.m`), sidebar (`Sidebar.m`), histogram & overlays (`Window.m`), ImageIO decoders (`Images.m`), PhotoKit bridge (`Photos.m`), FSEvents watcher (`Platform.m`), and menus/file ops (`Menus.m`).
- `Support/make-icon.swift` regenerates `Support/AppIcon.icns` or PNGs. `Support/set-default-app.swift` registers Loupe as the default photo handler. `Support/Loupe.entitlements` configures Hardened Runtime Photos access.

Run the test suite and linter:

```bash
blood test        # 20 unit tests covering sorting, filtering, Photos grouping, binary codecs, zoom, loading, and metadata
blood lint        # static checks on Blood sources
./Tests/smoke.sh  # exercises an isolated AppKit window across navigation, grid, search, lock zoom, HUD, multi-window, and undo
```
