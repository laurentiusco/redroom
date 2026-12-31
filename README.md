<div align="center">

<img src="Support/icon.png" width="128" height="128" alt="Redroom app icon" />

# Redroom

**A 692 KB native macOS photo, video, and audio viewer written in [Blood](https://github.com/anomalyco/blood).**

Open a photo to flip through its folder, drop an MKV, WebM, TS, AVI, FLV, or FLAC file to play it on Apple hardware, watch up to 4 videos side by side or in separate windows, zoom and pan live video, compress a 400 MB screen recording under 10 MB on-device, cast over AirPlay, or browse your Apple Photos library.<br />
Signed, Apple notarized, no catalog, no bundled FFmpeg or third-party runtimes.

[Download v1.9.0 (macOS 15+, Apple silicon)](https://github.com/laurentiusco/redroom/releases/latest) · [Install with Homebrew](#install) · [Why Redroom](#why-redroom) · [Built with Blood](#built-with-blood) · [Controls](#controls)

</div>

---

macOS still makes browsing local media harder than it should be. Preview opens only the one file you clicked. Quick Look vanishes the moment you click away and cannot zoom, pan, or show EXIF. Apple Photos wants to import everything into a library. QuickTime refuses MKV, WebM, Ogg, Opus, FLAC, and AVI, so everyone installs VLC or IINA and carries 120 MB+ of bundled libraries around.

Redroom opens photos, videos, and audio straight from disk and stays out of your way. Double-click one image in a 10,000-photo folder and pixels hit the screen in 29 ms while the rest of the folder scans in the background. Press `G` for a contact-sheet grid, `⌘F` to filter across filenames and folders, `⇧⌘L` to lock zoom across burst shots, or `⇧⌘P` to browse your Apple Photos library without touching Photos unless you ask.

For video and audio, Redroom ships five container demuxers written in Blood (Matroska/WebM, MPEG-TS, AVI, FLV, and Ogg) feeding macOS VideoToolbox and AudioToolbox directly. You get hardware H.264, HEVC, VP9, AV1, ProRes, and MJPEG playback, AirPlay casting (with instant lossless MP4 remux for MKV/TS/AVI/FLV), Picture-in-Picture, 200% volume boost, chapters, subtitle sync, A-B loop, Float-on-Top, HLS network streams, and on-device Compress to Target Size (`⇧⌥⌘E`) so a 400 MB screen recording or iPhone clip fits under 8 MB, 10 MB, 25 MB, or 100 MB for Discord, Slack, or email without uploading private footage or wrestling with HandBrake.

The signed, Apple-notarized `Redroom.app` bundle is 692 KB (349 KB zipped).

## Why Redroom

| | Redroom | Preview | QuickTime | VLC |
| --- | --- | --- | --- | --- |
| Click one photo, arrow through the folder | Yes | No | No | No |
| Contact-sheet grid (`G`), instant filter (`⌘F`), multi-select | Yes | No | No | No |
| Side-by-side Compare & Multi-Video Watch (2 to 4 photos or videos, `⇧C`) | Yes | No | No | No |
| Recursive subfolders with sticky headers | Yes | No | No | No |
| Direct Apple Photos, iCloud, and Live Photos | Yes (opt-in) | No | No | No |
| Lock zoom & pan across burst shots (`⇧⌘L`), HDR / EDR | Yes | Partial | No | No |
| EXIF, RGB histogram, exposure HUD (`H`), Apple Maps GPS | Yes | Separate modal | No | No |
| Lossless rotate (`⌘L`/`⌘R`), flip, SVG rotate/flip, Crop (`C`), Strip EXIF | Yes | Partial | No | No |
| Batch Convert / Resize (JPEG, PNG, HEIC, AVIF, TIFF, PDF, SVG) | Yes | One by one | No | No |
| Compress to Target Size (`⇧⌥⌘E`: 8/10/25/100 MB video, 200 KB–5 MB photo) | Yes | No | No | No |
| Apple Vision OCR (`Copy Text`) & Background Removal (`Copy Subject`) | Yes | Partial | No | No |
| MKV, WebM, MPEG-TS, AVI, FLV, Ogg, Opus, FLAC playback + live video zoom (up to 8×) | Yes | No | No | Yes |
| AirPlay casting (including 1-click lossless remux for MKV/TS/AVI/FLV) | Yes | No | MP4/MOV only | No |
| Picture-in-Picture (`⌃⌘P`), Float-on-Top (`⌃⌘T`), 200% boost | Yes | No | PiP & Float | Partial |
| Chapters, SRT/VTT/ASS subtitles with sync & size, A-B loop, HLS URLs (`⌘U`) | Yes | No | Limited | Yes |
| Signed & notarized bundle size | **692 KB** | System app | System app | ~120 MB+ |

Redroom talks directly to AppKit, ImageIO, VideoToolbox, AudioToolbox, AVKit, and PhotoKit. Trackpad gestures (pinch-to-zoom, two-finger double-tap, horizontal swipe, inertial pan), AirPlay, Picture-in-Picture, and HDR output work natively instead of through a cross-platform wrapper.

## Install

Requires an Apple silicon Mac running macOS 15 or later. Releases are Developer ID signed and Apple notarized.

### Homebrew

```bash
brew install --cask laurentiusco/tap/redroom
```

### Direct download

Download `Redroom-1.9.0-macos-arm64.zip` from [GitHub Releases](https://github.com/laurentiusco/redroom/releases/latest), unzip `Redroom.app`, and drag it to `Applications`.

### Build from source

Install Xcode Command Line Tools and [Blood 0.0.27](https://github.com/anomalyco/blood) (pinned in `package.blood`), then build:

```bash
git clone https://github.com/laurentiusco/redroom.git
cd redroom
./build.sh
open build/Redroom.app
```

`./build.sh` compiles the Blood core as a `--opt z --lto full` static library, links the Objective-C host as a single LTO unity build with `objc_direct` dispatch and machine outlining, strips symbols, converts `Info.plist` to binary format, and signs `build/Redroom.app`. Pass `--install` to copy into `~/Applications` and register with Launch Services. Release builds also support Developer ID signing and Apple notarization:

```bash
SIGN_IDENTITY="Developer ID Application: ..." ./build.sh --notarize [keychain-profile] --install
```

### Set Redroom as your default photo & video viewer

On first launch, Redroom offers a one-click sheet to register as the default handler for **Photos & Videos**, **Photos Only**, or **Videos Only** (JPEG, PNG, HEIC, GIF, TIFF, WebP, AVIF, JPEG XL, SVG, camera RAW, MP4, MOV, M4V, MKV, WebM, MPEG-TS, AVI, and FLV). You can also open that sheet anytime from `Redroom -> Set as Default Viewer…`, or run the CLI helper:

```bash
swift Support/set-default-app.swift /Applications/Redroom.app
```

Pass `--photos-only` or `--videos-only` to limit the CLI script. To revert any file type later, open Get Info in Finder, pick another app under Open with, and click Change All.

## Built with Blood

Redroom's application logic and container demuxers are written in [Blood](https://github.com/anomalyco/blood) (`0.0.27`), a compiled systems language with explicit ownership, algebraic effect tracking, and direct C FFI, paired with a thin Objective-C host over AppKit and Apple's media frameworks.

- **Tiny ahead-of-time arm64 binary.** No garbage collector, no VM, and no bundled frameworks. Compiling the Blood core with `--opt z --lto full` alongside a full-LTO Objective-C unity build keeps the notarized `Redroom.app` bundle at 692 KB (655 KB signed Mach-O binary), including five container demuxers, subtitle parsers, target-size compression planner, and Vision tools.
- **Explicit OS boundary (`needs { Mac }`).** Every platform call (AppKit views, ImageIO, PhotoKit, AVKit, FSEvents, Finder operations, preferences) crosses one `extern service Mac` interface in `src/platform.blood`. Album grouping, natural sorting, filtering, zoom math, loading tickets, and EXIF formatting stay pure and unit-tested without launching a window.
- **Direct C ABI and zero-copy slices.** `@repr(C)` structs (`Lens`, `MkvPacket`) and borrowed `[u8]` slices pass directly between Blood and Objective-C. Folder scans, Photos fetches, track metadata, and EXIF data move as packed little-endian byte buffers instead of JSON.
- **Five pure-Blood container demuxers.** `src/mkv.blood`, `src/demux.blood`, and `src/subtitles.blood` parse Matroska/WebM (tracks, `SeekHead`, `Cues`, clusters, chapters, Xiph/Fixed/EBML lacing), MPEG-TS/BDAV (`PAT`/`PMT`/`PES`, Annex-B to `avcC`/`hvcC`, ADTS to AAC), RIFF AVI (`hdrl`/`strl`/`movi`/`idx1`), FLV (AVC/AAC/MP3), Ogg (OpusHead, 3-header Vorbis Xiph, OggFLAC), and SRT/WebVTT/ASS subtitles straight off an `mmap`'d file. Compressed packets go directly into macOS `VideoToolbox` (H.264, HEVC, VP9, AV1, ProRes, MPEG-2, MJPEG) and `AudioToolbox` (AAC, Opus, Vorbis, FLAC, MP3, AC-3, E-AC-3, ALAC, PCM). No FFmpeg, no `libmpv`, no external codecs.

## Performance and size

Measured on an Apple silicon Mac against a 10,000-photo folder tree (20 subfolders plus 1,000 non-image files) and a flat 10,000-photo directory:

| Metric | Result |
| --- | --- |
| Signed & notarized `Redroom.app` bundle | **692 KB** (349 KB zip download) |
| Signed arm64 executable | **655 KB** (671,072 bytes) |
| MKV 1080p60 demux (38.3 MB) | **0.006 ms** open, **0.86 ms** full scan (**41.6 GB/s**) |
| MPEG-TS 1080p60 demux (39.4 MB) | **0.060 ms** open, **7.12 ms** full scan (**5.15 GB/s**) |
| Lossless MKV to MP4 remux (38.3 MB) | **37.3 ms** (**1.03 GB/s**) |
| Open 1 photo in a 10,000-photo folder | **29 ms** to pixels on screen |
| Scan and sort 10,000 photos | **~52 ms** end to end (~2 ms to re-sort by name) |
| Full-resolution 12 MP decode | **~20 ms** JPEG, **~25 ms** PNG |

How it stays fast:

- **Immediate first-photo decode.** Opening a single photo (or restoring your last session) seeds that photo and starts decoding right away instead of waiting for the folder scan.
- **Extension-cached directory scans.** `redroom_scan` caches `UTType` conformance per lowercase extension instead of hitting Launch Services on every file, falling back to content-type and ImageIO sniffing only for extensionless or unknown files.
- **Pure-Blood ASCII natural sort.** Filename sorting runs directly on UTF-8 bytes in Blood following Finder's rules and falls back to `localizedStandardCompare:` only for non-ASCII names, rare punctuation, or ties.
- **Isolated, cancellable decode queues.** Full-resolution decodes run on a `UserInteractive` queue so fast sidebar or grid scrolling never stalls the active photo. Recycled cells cancel off-screen thumbnail decodes, and stepping past a photo cancels stale prefetch work.
- **Direct HDR ImageIO decoding.** Upright full-resolution images decode through `CGImageSourceCreateImageAtIndex` with `kCGImageSourceDecodeToHDR`, bypassing ImageIO's thumbnail resampler while keeping Apple Gain Map and PQ/HLG HDR intact on XDR displays.
- **Adaptive key-repeat loading.** Deliberate clicks and steps start full-resolution decoding with zero delay. Rapid stepping (< 70 ms between steps, such as holding an arrow key) flips through cached thumbnails and waits 45 ms before queuing a full decode.
- **Compressed multi-resolution icon.** `Support/AppIcon.icns` packs 6 resolutions (32, 64, 128, 256, 512, and 1024 px) as 8-bit indexed RGBA PNGs (`PLTE` + full 8-bit `tRNS` alpha) compressed with Zopfli, at 24 KB total (>= 46.5 dB PSNR across all 6 sizes).

## Opening media

- **Files and folders on disk:** Double-click any photo, video, or audio file in Finder to browse its siblings, right-click a folder or selection and choose Quick Actions / Services -> Open in Redroom, drop items on the Dock icon or window, press `⌘O`, or pass paths from the terminal:

```bash
/Applications/Redroom.app/Contents/MacOS/Redroom ~/Movies
```

- **Network streams:** Press `⌘U` (`File -> Open Network URL…`) to play HTTP/HTTPS video or HLS (`.m3u8`) streams directly in Redroom.
- **Apple Photos library:** Press `⇧⌘P`, open `File -> Photos Library` (All Photos, Favorites, Screenshots, or any album), click **Photos Library** on the start screen, or drop a `.photoslibrary` bundle onto the window. All Photos, Favorites, and Screenshots group newest-first under sticky month headers, fetch iCloud originals on demand, play Live Photos and videos inline, toggle Favorites with `.`, and refresh live via PhotoKit.

Opening a single file automatically hides the sidebar for edge-to-edge viewing (press `⌃⌘S` or click the sidebar button to reveal it anytime, and `←`/`→` still flips through sibling files). Opening a second video from Finder while a video is already playing automatically opens a new cascaded window so both play simultaneously, and opening 2 to 4 videos at once enters side-by-side multi-video mode (`⇧C`, with Play/Pause All, Sync, per-tile mute/scrub, and synced zoom). You can also right-click any item or selection and choose **Open in New Window** (`⇧⌘N`). Opening a folder, multi-file selection, or Apple Photos library shows the sidebar automatically. The top toolbar adapts to what is open: photos show zoom, compress, and slideshow controls, videos keep zoom active alongside Picture-in-Picture, AirPlay, and Compress to Size, and audio shows AirPlay without disabled placeholders. Opening a disk folder includes its subfolders by default (toggle with `View -> Include Subfolders`). Redroom remembers window size and position, sidebar state, background preference, sort order, playback resume positions (for media over 60 seconds), and your last open folder/file.

## Controls

| Action | Keys / gesture |
| --- | --- |
| Next / previous item | → ←, ↓ ↑ (when not playing media), Page Down / Page Up, Space / ⇧Space, two-finger swipe, hover arrows |
| First / last item | Home / End |
| Contact-sheet Grid View | G (arrows move, Return opens, Esc exits, ⌘=/⌘− resizes tiles) |
| Multi-select & bulk actions | ⌘-click, ⇧-click, ⌘A (Select All), Esc clears; floating bulk bar for Convert, Rotate, Rename, Trash |
| Side-by-side Compare & Multi-Video Watch (2 to 4 items) | ⇧C (synced zoom/pan for photos; Play/Pause All with Space, Sync with S, Mute with M, per-tile scrub/zoom for videos; Esc exits) |
| Instant search / filter | ⌘F (multi-term match across names, folders, extensions, months; Esc clears) |
| Open Photos Library | ⇧⌘P (or File -> Photos Library for Favorites, Screenshots, and albums) |
| Open Network URL (HTTP / HLS `.m3u8`) | ⌘U |
| New Window / Open Selected in New Window | ⌘N / ⇧⌘N (also auto-spawns a new window when opening a 2nd video while one is playing) |
| Zoom & pan (photos and live videos, up to 8×) | ⌘= / ⌘− / ⌘0 / ⌘1, pinch, ⌘+scroll, drag or two-finger scroll to pan while zoomed, two-finger double-tap |
| Lock zoom & pan across photos | ⇧⌘L |
| Toggle sidebar / Info inspector / Exposure HUD | ⌃⌘S / ⌘I / H |
| Cycle canvas background (Dark / Black / Light / Checkerboard) | B |
| Full screen / Float on Top | F or ⌃⌘F / ⌃⌘T |
| Rotate / Flip (lossless EXIF & reversible SVG) | ⌘L / ⌘R, Image -> Flip Horizontal / Vertical |
| Interactive Crop / Convert & Resize | C / ⌥⌘E (JPEG, PNG, HEIC, AVIF, TIFF, PDF, SVG 2×/4×, Video -> MP4/HEVC/GIF) |
| Compress to Target Size (images & video, single or bulk) | ⇧⌥⌘E (8/10/25/100 MB video presets, 200 KB–5 MB photo presets, custom MB/KB, H.264/HEVC, JPEG/HEIC/AVIF) |
| Strip EXIF & GPS / Vision OCR / Remove Background | Image / Edit / right-click context menu |
| Play / pause, seek, frame-step, speed | Space/K, click video (double-click fullscreen, hold for 2×), ←/→ (±5s), J/L (±10s), 0–9 (0–90%), two-finger trackpad scrub/volume, , / . frame-step, [ / ] speed |
| Hardware media keys & Now Playing | MacBook Play/Pause (F8), AirPods, Control Center, Lock Screen |
| Volume (up to 200% boost) & Mute | ↑ / ↓, two-finger vertical scroll, HUD volume bar (crimson >100%), M mute |
| AirPlay / Cast, PiP & Fit Window to Video | Top toolbar AirPlay / PiP, ⌃⌘P for PiP, ⌘2 Fit Window to Video |
| Inline Visual Trim & Lossless MP4 Remux | ⌘T (drag trim handles live on timeline), File -> Remux to MP4 (Lossless) |
| Chapters, A-B Loop, Aspect Ratio, Preview Rotate | ⌘[ / ⌘] (chapters), A (set A -> B -> clear), V (aspect), Playback -> Rotate Video Preview 90° |
| Subtitles (embedded + sibling / `Subs/` `.srt`/`.vtt`/`.ass`) | CC button, ⇧, / ⇧. (±0.25s sync), Playback -> Cycle Subtitle Size |
| Auto-Play Next in Folder / Save Video Frame | Playback menu (also prevents display sleep & hides fullscreen cursor) |
| Slideshow play / pause / Favorite (Photos Library) | P (2s to 10s) / . |
| Rename / Batch Rename / Copy or Move to Folder | ⇧⌘E / File menu / right-click |
| Copy / Copy Path / Show in Finder / Print / Trash / Undo | ⌘C / ⌥⌘C / ⇧⌘R / ⌘P / ⌘⌫ / ⌘Z |

## Architecture and tests

- `src/main.blood` manages per-window Blood `Viewer` handles (`redroom_new_viewer` / `redroom_drop_viewer`) and dispatches AppKit events.
- `src/viewer.blood` handles opening, Photos library sources, filtering, session restoration, folder refreshes, slideshows, single and batch rotate/flip/Trash, rename, and undo.
- `src/album.blood` decodes binary scan buffers, groups subfolders or Photos months, filters multi-term search queries, and runs natural and date sorting.
- `src/mkv.blood`, `src/demux.blood`, `src/subtitles.blood`, and `src/compress.blood` implement the five zero-copy pure-Blood container demuxers (Matroska/WebM with chapters, MPEG-TS/BDAV, RIFF AVI, FLV, and Ogg Opus/Vorbis/FLAC), Annex-B to `avcC`/`hvcC` and ADTS conversion, SRT/WebVTT/ASS subtitle parsing, and target-size video bitrate/resolution planning.
- `src/loading.blood` manages selection tickets, adaptive full-decode timing, and directional neighbor prefetching.
- `src/canvas.blood`, `src/menus.blood`, and `src/inspector.blood` handle zoom math, EXIF rotate/flip orientation algebra, menu/toolbar tables, HUD formatting, and metadata presentation.
- `src/platform.blood` declares the C FFI interface. `macos/` implements the multi-window AppKit host (`App.m`), HDR/animated canvas (`Canvas.m`), hardware VideoToolbox/AudioToolbox/AVPlayer engine with AirPlay, PiP, 200% boost tap, lossless MP4 remux, chapters, A-B loop, sleep assertion, and audio album-art card (`Video.m`), Vision OCR/background removal, Crop, Compare, parallel Convert/Resize, and Batch Rename (`Tools.m`), contact-sheet grid (`Grid.m`), sidebar (`Sidebar.m`), histogram & overlays (`Window.m`), ImageIO decoders (`Images.m`), PhotoKit bridge (`Photos.m`), SVG/EXIF transforms & FSEvents watcher (`Platform.m`), and intelligent menus (`Menus.m`).
- `Support/make-icon.swift` regenerates `Support/AppIcon.icns` or PNGs. `Support/set-default-app.swift` registers Redroom as the default photo handler (including JPEG XL and SVG). `Support/Redroom.entitlements` configures Hardened Runtime Photos access.

Run the test suite and linter:

```bash
blood test        # 30 unit tests covering sorting, filtering, Photos grouping, MKV/WebM/FLV/Ogg/Annex-B demuxing, chapters, subtitles, target-size planning, EXIF flip/rotate, zoom, loading, and metadata
blood lint        # static checks on Blood sources
./Tests/smoke.sh  # exercises an isolated AppKit window across photos, grid, search, multi-select, bulk actions, SVG rotate/flip, Compare, Strip EXIF, MKV/WebM/HEVC+FLAC/TS/AVI/FLV/Opus/MP3 playback, Float-on-Top, lossless MP4 remux, target-size compression, and undo
```
