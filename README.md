<div align="center">

<img src="Support/icon.png" width="128" height="128" alt="Redroom app icon" />

# Redroom

**A 664 KB native macOS photo and video viewer written in [Blood](https://github.com/anomalyco/blood).**

Open any photo to browse its folder, open a directory to browse the whole tree, or browse your Apple Photos library.<br />
Signed, Apple notarized, no catalog, no third-party runtime dependencies.

[Download v1.4.0 (macOS 15+, Apple silicon)](https://github.com/laurentiusco/redroom/releases/latest) · [Install with Homebrew](#install) · [Why Redroom](#why-redroom) · [Built with Blood](#built-with-blood) · [Controls](#controls)

</div>

---

macOS still has no great built-in way to flip through a folder of photos. Preview opens only the single file you clicked. Quick Look vanishes the moment you click away and cannot zoom, pan, or inspect EXIF data. Apple Photos wants to import everything into a managed library.

Redroom opens photos and videos straight from disk and gets out of the way. Double-click one image in a 10,000-photo folder and it is on screen in 29 ms while the rest of the folder scans in the background. Press `G` for a contact-sheet grid, `⌘F` to filter instantly across filenames and folders, `⇧⌘L` to lock zoom while comparing burst shots, or `⇧⌘P` to browse your Apple Photos library (including iCloud Photos, Live Photos, and albums) without ever touching Photos unless you ask.

The signed, Apple-notarized `Redroom.app` bundle is 664 KB (311 KB zipped).

## Why Redroom

| | Redroom | Preview | Quick Look | Apple Photos |
| --- | --- | --- | --- | --- |
| Click one photo, arrow through the folder | Yes | No | Loses focus easily | No |
| Contact-sheet grid (`G`), instant filter (`⌘F`), multi-select | Yes | No | No | Library-only |
| Side-by-side synced Compare (2–4 photos, `⇧C`) | Yes | No | No | No |
| Recursive subfolders with sticky headers | Yes | No | No | Only via import |
| Direct Apple Photos, iCloud & Live Photos | Yes (opt-in) | No | No | Yes |
| Lock zoom & pan across burst shots (`⇧⌘L`) | Yes | No | No | No |
| HDR / EDR on XDR displays | Yes | Yes | Yes | Yes |
| Canvas backgrounds & transparency checkerboard (`B`) | Yes | No | No | No |
| EXIF, RGB histogram, exposure HUD (`H`), Apple Maps GPS | Yes | Separate modal | No | Partial |
| Lossless rotate (`⌘L`/`⌘R`), flip, SVG rotate/flip, Crop (`C`), Strip EXIF | Yes | Partial | No | Library-only |
| Parallel batch Convert / Resize (JPEG, PNG, HEIC, AVIF, TIFF, PDF, SVG) | Yes | One by one | No | Export only |
| Apple Vision OCR (`Copy Text`) & Background Removal (`Copy Subject`) | Yes | Partial | Partial | Partial |
| Native MKV & WebM hardware playback (Blood demuxer + VideoToolbox) | Yes | No | No | No |
| RAW, HEIC, AVIF, JPEG XL, SVG, animated WebP/APNG/JXL/GIF, video | Yes | Partial | Limited | Library-only |
| Multi-window (`⌘N`) & live folder reload | Yes | Partial | N/A | No |
| Signed & notarized bundle size | **664 KB** | System app | System app | System app |

Unlike Electron or cross-platform Qt viewers that ship 80 to 200 MB runtimes and feel slightly off on a Mac trackpad, Redroom talks directly to AppKit, ImageIO, AVKit, and PhotoKit. Every gesture (pinch-to-zoom, two-finger double-tap, horizontal swipe between photos, inertial pan) behaves like a native macOS app because it is one.

## Install

Requires an Apple silicon Mac running macOS 15 or later. Releases are Developer ID signed and Apple notarized.

### Homebrew

```bash
brew install --cask laurentiusco/tap/redroom
```

### Direct download

Download `Redroom-1.4.0-macos-arm64.zip` from [GitHub Releases](https://github.com/laurentiusco/redroom/releases/latest), unzip `Redroom.app`, and drag it to `Applications`.

### Build from source

Install Xcode Command Line Tools and [Blood 0.0.27](https://github.com/anomalyco/blood) (pinned in `package.blood`), then build:

```bash
git clone https://github.com/laurentiusco/redroom.git
cd redroom
./build.sh
open build/Redroom.app
```

`./build.sh` compiles with `--opt z --lto full`, strips symbols, converts `Info.plist` to binary format, and signs `build/Redroom.app`. Pass `--install` to copy into `~/Applications` and register with Launch Services. Release builds also support Developer ID signing and Apple notarization:

```bash
SIGN_IDENTITY="Developer ID Application: ..." ./build.sh --notarize [keychain-profile] --install
```

### Set Redroom as your default photo viewer

To register an installed copy as the default handler for JPEG, PNG, HEIC, GIF, TIFF, WebP, AVIF, JPEG XL, SVG, and every camera RAW format ImageIO supports:

```bash
swift Support/set-default-app.swift /Applications/Redroom.app
```

(Use `~/Applications/Redroom.app` if installed with `./build.sh --install`.) To revert any file type later, open Get Info in Finder, pick another app under Open with, and click Change All.

## Built with Blood

Redroom's application logic is written in [Blood](https://github.com/anomalyco/blood) (`0.0.27`), a compiled systems language with explicit ownership, algebraic effect tracking, and direct C FFI, paired with a thin Objective-C host over AppKit, ImageIO, AVKit, and PhotoKit.

- **Tiny ahead-of-time arm64 binary.** No garbage collector, no runtime VM, and no bundled frameworks. Compiling with `--opt z --lto full` keeps the entire notarized bundle at 664 KB, including the MKV/WebM demuxer and Vision tools.
- **Explicit OS boundary (`needs { Mac }`).** Every platform interaction (AppKit views, ImageIO decoding, PhotoKit, AVKit, FSEvents, Finder operations, preferences) lives behind one compact `extern service Mac` interface in `src/platform.blood`. Album grouping, natural sorting, filtering, zoom math, loading tickets, and EXIF formatting stay pure and unit-tested without launching a window.
- **Direct C ABI and zero-copy slices.** `@repr(C)` structs (`Lens`) and borrowed `[u8]` slices cross straight between Blood and Objective-C. Folder scans, Photos library fetches, path lists, and EXIF metadata travel as packed little-endian byte buffers instead of JSON.
- **Zero-copy Blood MKV/WebM demuxer.** `src/mkv.blood` and `src/subtitles.blood` parse Matroska/WebM EBML tracks, `SeekHead`, `Cues`, clusters, Xiph/Fixed/EBML lacing, and SRT/WebVTT/ASS subtitles straight off an `mmap`'d file and feed compressed frames directly into macOS `VideoToolbox` (hardware H.264, HEVC, VP9, AV1, ProRes) and `AudioToolbox` (AAC, Opus, Vorbis, FLAC, MP3, AC-3, E-AC-3, ALAC, PCM). No bundled FFmpeg or `libmpv`.

## Performance and size

Measured on an Apple silicon Mac against a 10,000-photo folder tree (20 subfolders plus 1,000 non-image files) and a flat 10,000-photo directory:

| Metric | Result |
| --- | --- |
| Signed & notarized `Redroom.app` bundle | **664 KB** (311 KB zip download) |
| Open 1 photo in a 10,000-photo folder | **29 ms** to pixels on screen |
| Scan and sort 10,000 photos | **~52 ms** end to end (~2 ms to re-sort by name) |
| Full-resolution 12 MP decode | **~20 ms** JPEG, **~25 ms** PNG |

How it stays fast:

- **Immediate first-photo decode.** Opening a single photo (or restoring your last session) seeds that photo and starts decoding immediately instead of waiting for the folder scan to finish.
- **Extension-cached directory scans.** `redroom_scan` caches `UTType` conformance per lowercase extension instead of hitting Launch Services for every file, falling back to content-type and ImageIO sniffing only for extensionless or unrecognized files.
- **Pure-Blood ASCII natural sort.** Filename sorting runs directly on UTF-8 bytes in Blood following Finder's ordering rules and falls back to `localizedStandardCompare:` only for non-ASCII names, rare punctuation, or exact ties.
- **Isolated, cancellable decode queues.** Full-resolution decodes run on a `UserInteractive` queue so fast sidebar or grid scrolling never stalls the active photo. Recycled sidebar and grid cells cancel off-screen thumbnail decodes, and stepping past a photo cancels stale prefetch work.
- **Direct HDR ImageIO decoding.** Upright full-resolution images decode through `CGImageSourceCreateImageAtIndex` with `kCGImageSourceDecodeToHDR`, avoiding ImageIO's thumbnail resampler while preserving Apple Gain Map and PQ/HLG HDR on XDR displays.
- **Adaptive key-repeat loading.** Deliberate clicks and steps start full-resolution decoding with zero delay. Rapid stepping (< 70 ms between steps, such as holding an arrow key) flips through cached thumbnails and waits 45 ms before queuing a full decode.
- **Compressed multi-resolution icon.** `Support/AppIcon.icns` packs 6 unique resolutions (32, 64, 128, 256, 512, and 1024 px) as 8-bit indexed RGBA PNGs (`PLTE` + full 8-bit `tRNS` alpha) compressed with Zopfli, reaching 56.7 dB PSNR at 44 KB total.

## Opening photos

- **Files and folders on disk:** Double-click any photo or video in Finder to browse its siblings, right-click a folder or selection and choose Quick Actions / Services -> Open in Redroom, drop items on the Dock icon or window, press `⌘O`, or pass paths from the terminal:

```bash
/Applications/Redroom.app/Contents/MacOS/Redroom ~/Pictures/Trip
```

- **Apple Photos library:** Press `⇧⌘P`, open `File -> Photos Library` (All Photos, Favorites, Screenshots, or any album), click **Photos Library** on the start screen, or drop a `.photoslibrary` bundle onto the window. All Photos, Favorites, and Screenshots group newest-first under sticky month headers (`December 2026`, `November 2026`), fetch iCloud originals on demand, play Live Photos and videos inline, toggle Favorites with `.`, and refresh live via PhotoKit.

Opening a disk folder includes its subfolders by default (toggle with View -> Include Subfolders). Redroom remembers window size and position, sidebar state, background preference, sort order, and your last open folder/photo.

## Controls

| Action | Keys / gesture |
| --- | --- |
| Next / previous photo | → ←, ↓ ↑, Page Down / Page Up, Space / ⇧Space, two-finger swipe, hover arrows |
| First / last photo | Home / End |
| Contact-sheet Grid View | G (arrows move, Return opens, Esc exits, ⌘=/⌘− resizes tiles) |
| Multi-select & bulk actions | ⌘-click, ⇧-click, ⌘A (Select All), Esc clears; floating bulk bar for Convert, Rotate, Rename, Trash |
| Side-by-side Compare (2–4 images) | ⇧C (synchronized zoom and pan across all panes; Esc exits) |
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
| Rotate / Flip (lossless EXIF & reversible SVG) | ⌘L / ⌘R, Image -> Flip Horizontal / Vertical |
| Interactive Crop | C (Free, 1:1, 4:3, 16:9, 3:2 presets; Apply with ⌘Z undo or Save Copy) |
| Convert / Resize (single or batch) | ⌥⌘E (JPEG, PNG, HEIC, AVIF, TIFF, PDF, SVG 2×/4×, Video -> MP4/HEVC/GIF) |
| Strip EXIF & GPS / Vision OCR / Remove Background | Image / Edit / right-click context menu |
| Video playback (MP4, MOV, MKV, WebM) | Space or K play/pause, J/L seek ±10s, ⌥←/⌥→ seek ±5s, , / . frame-step, [ / ] speed, M mute, drag `.srt`/`.vtt` onto window |
| Favorite / unfavorite (Photos Library) | . |
| Slideshow play / pause | P (Esc stops; 2s, 3s, 5s, 10s in Image -> Slide Duration) |
| Rename / Batch Rename / Copy or Move to Folder | ⇧⌘E / File menu / right-click |
| Copy / Copy Path / Show in Finder / Print | ⌘C / ⌥⌘C / ⇧⌘R / ⌘P |
| Move to Trash / Delete from Photos | ⌘⌫ |
| Undo (trash, rotate, flip, crop, strip metadata, bulk ops) | ⌘Z |
| Context menu | Right-click (automatically adapts to format, writability, and selection) |
| Drag into another app (disk files) | Drag a thumbnail from the sidebar |

## Architecture and tests

- `src/main.blood` manages per-window Blood `Viewer` handles (`redroom_new_viewer` / `redroom_drop_viewer`) and dispatches AppKit events.
- `src/viewer.blood` handles opening, Photos library sources, filtering, session restoration, folder refreshes, slideshows, single and batch rotate/flip/Trash, rename, and undo.
- `src/album.blood` decodes binary scan buffers, groups subfolders or Photos months, filters multi-term search queries, and runs natural and date sorting.
- `src/mkv.blood` and `src/subtitles.blood` implement the zero-copy EBML/Matroska/WebM container demuxer (tracks, SeekHead, Cues, clusters, lacing) and SRT/WebVTT/ASS subtitle parser.
- `src/loading.blood` manages selection tickets, adaptive full-decode timing, and directional neighbor prefetching.
- `src/canvas.blood`, `src/menus.blood`, and `src/inspector.blood` handle zoom math, EXIF rotate/flip orientation algebra, menu/toolbar tables, HUD formatting, and metadata presentation.
- `src/platform.blood` declares the C FFI interface. `macos/` implements the multi-window AppKit host (`App.m`), HDR/animated canvas (`Canvas.m`), hardware VideoToolbox/AudioToolbox MKV/WebM & AVPlayer engine (`Video.m`), Vision OCR/background removal, Crop, Compare, parallel Convert/Resize, and Batch Rename (`Tools.m`), contact-sheet grid (`Grid.m`), sidebar (`Sidebar.m`), histogram & overlays (`Window.m`), ImageIO decoders (`Images.m`), PhotoKit bridge (`Photos.m`), SVG/EXIF transforms & FSEvents watcher (`Platform.m`), and intelligent menus (`Menus.m`).
- `Support/make-icon.swift` regenerates `Support/AppIcon.icns` or PNGs. `Support/set-default-app.swift` registers Redroom as the default photo handler (including JPEG XL and SVG). `Support/Redroom.entitlements` configures Hardened Runtime Photos access.

Run the test suite and linter:

```bash
blood test        # 23 unit tests covering sorting, filtering, Photos grouping, MKV/WebM demuxing, subtitles, EXIF flip/rotate, zoom, loading, and metadata
blood lint        # static checks on Blood sources
./Tests/smoke.sh  # exercises an isolated AppKit window across navigation, grid, search, multi-select, bulk actions, SVG rotate/flip, Compare, Strip EXIF, MKV/WebM hardware playback, and undo
```
