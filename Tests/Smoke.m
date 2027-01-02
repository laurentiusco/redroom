#import "Window.h"
#import <unistd.h>

#define CHECK(x) do { if (!(x)) { fprintf(stderr, "Failed line %d: %s\n", __LINE__, #x); exit(1); } } while (0)
#define WAIT_FOR(x) do { \
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:5]; \
    while (!(x) && deadline.timeIntervalSinceNow > 0) { \
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]]; \
    } \
    CHECK(x); \
} while (0)

// Only the Trash destination is simulated. Restoration still uses the real
// file manager. Never put a fixture in the user's Trash.
uint64_t redroom_test_trash(TEXT(file), uint8_t *out, size_t capacity) {
    NSString *path = STRING(file);
    NSString *destination = [NSFileManager.defaultManager.currentDirectoryPath stringByAppendingPathComponent:@"trashed.jpg"];
    NSData *data = [destination dataUsingEncoding:NSUTF8StringEncoding];
    CHECK(data.length <= capacity);
    if (![NSFileManager.defaultManager moveItemAtPath:path toPath:destination error:nil]) return 0;
    memcpy(out, data.bytes, data.length);
    return data.length;
}

static void CheckWindow(NSURL *folder) {
    NSURL *first = [folder URLByAppendingPathComponent:@"photo2.jpg"];
    NSURL *second = [folder URLByAppendingPathComponent:@"photo10.png"];
    NSURL *nested = [folder URLByAppendingPathComponent:@"Trip/nested.png"];
    CHECK(host.window.contentView != nil);
    CHECK(host.window.toolbar.items.count == 12);
    [host.window layoutIfNeeded];
    // Open a folder first so photo toolbar items are visible and verify native bordered hit areas.
    LPOpen(@[folder]);
    WAIT_FOR(host.table.photoCount == 3 && [host.window.subtitle containsString:@"800 × 480"]);
    [host.window layoutIfNeeded];
    for (NSString *tid in @[@"sidebar", @"grid", @"zoomOut", @"zoom", @"zoomIn", @"compress", @"play", @"share", @"info"]) {
        NSButton *tb = host.buttons[tid];
        CHECK(tb != nil && tb.bordered && tb.frame.size.width >= 34 && tb.frame.size.height >= 28);
        CHECK(tb.toolTip.length > 0 && host.toolbarItems[tid].toolTip.length > 0);
        CHECK(!host.toolbarItems[tid].hidden);
    }
    CHECK(host.toolbarItems[@"togglePiP"].hidden && host.toolbarItems[@"airplayCast"].hidden);
    CHECK(host.pane.canvas.bounds.size.width > 100);
    CHECK(host.table.bounds.size.width >= 100);
    CHECK(host.inspector.collapsed);
    CHECK(!host.sidebar.collapsed);
    CHECK(host.table.rows.count == 5);
    // Opening a single file automatically collapses the sidebar; opening a folder restores it.
    LPOpen(@[first]);
    WAIT_FOR(host.sidebar.collapsed && [host.window.title isEqual:@"photo2.jpg"]);
    LPOpen(@[folder]);
    WAIT_FOR(!host.sidebar.collapsed && host.table.photoCount == 3 && [host.window.subtitle containsString:@"800 × 480"]);
    CHECK([host.window.title isEqual:@"photo2.jpg"]);
    CHECK(host.pane.canvas.photo.image != nil);
    CHECK(LPEvent(@"key", @"", 124));
    CHECK([host.window.title isEqual:@"photo10.png"]);
    CHECK(LPEvent(@"first", @"", 0));
    CHECK(LPEvent(@"play", @"", 0));
    CHECK(host.pane.playing && host.timer.valid);
    CHECK(LPEvent(@"escape", @"", 0));
    CHECK(!host.pane.playing && !host.timer.valid);
    CHECK(LPEvent(@"info", @"", 0));
    CHECK(!host.inspector.collapsed);
    CHECK(LPEvent(@"right", @"", 0));
    CHECK([appDelegate.commands[@"undo"].title isEqual:@"Undo Rotate"]);
    WAIT_FOR([host.window.subtitle containsString:@"480 × 800"] && [host.info.string containsString:@"480 × 800"]);
    CHECK(LPEvent(@"undo", @"", 0));
    CHECK([appDelegate.commands[@"undo"].title isEqual:@"Undo"]);
    WAIT_FOR([host.window.subtitle containsString:@"800 × 480"]);

    // Lock zoom preserves magnification when stepping to the next photo
    CHECK(LPEvent(@"100", @"", 0));
    WAIT_FOR(fabs(host.window.backingScaleFactor * host.pane.canvas.magnification - 1.0) < 0.001);
    CHECK(LPEvent(@"lockZoom", @"", 0));
    CHECK(host.pane.canvas.zoomLocked);
    CHECK(LPEvent(@"next", @"", 0));
    WAIT_FOR([host.pane.canvas.path.lastPathComponent isEqual:@"photo10.png"]);
    CHECK(fabs(host.window.backingScaleFactor * host.pane.canvas.magnification - 1.0) < 0.01);
    CHECK(LPEvent(@"lockZoom", @"", 0));
    CHECK(!host.pane.canvas.zoomLocked);
    CHECK(LPEvent(@"first", @"", 0));

    // Background cycle, HUD overlay, Grid view, Search filter, Reverse sort
    CHECK(LPEvent(@"cycleBg", @"", 0));
    CHECK([host.pane.backgroundMode isEqual:@"black"]);
    CHECK(LPEvent(@"bgChecker", @"", 0));
    CHECK([host.pane.backgroundMode isEqual:@"checker"]);
    CHECK(LPEvent(@"bgDark", @"", 0));

    CHECK(LPEvent(@"hud", @"", 0));
    CHECK(host.pane.hudVisible);
    WAIT_FOR(host.pane.hud.stringValue.length > 0);
    CHECK(LPEvent(@"hud", @"", 0));

    CHECK(LPEvent(@"grid", @"", 0));
    CHECK(host.pane.gridVisible && !host.pane.grid.hidden);
    CHECK(LPEvent(@"openSelected", @"", 0));
    CHECK(!host.pane.gridVisible && host.pane.grid.hidden);

    CHECK(LPEvent(@"filter", @"trip", 0));
    CHECK(host.table.photoCount == 1);
    CHECK([host.window.title isEqual:@"nested.png"]);
    CHECK(LPEvent(@"filter", @"", 0));
    CHECK(host.table.photoCount == 3);

    CHECK(LPEvent(@"reverse", @"", 0));
    CHECK([host.table.rows.lastObject isEqual:first.path.stringByStandardizingPath]);
    CHECK(LPEvent(@"reverse", @"", 0));
    CHECK(LPEvent(@"first", @"", 0));

    // Trash & undo
    CHECK(LPEvent(@"trash", @"", 0));
    CHECK([appDelegate.commands[@"undo"].title isEqual:@"Undo Move to Trash"]);
    CHECK(![NSFileManager.defaultManager fileExistsAtPath:first.path]);
    CHECK([host.window.title isEqual:@"photo10.png"]);
    CHECK(LPEvent(@"undo", @"", 0));
    CHECK([NSFileManager.defaultManager fileExistsAtPath:first.path]);
    CHECK([host.window.title isEqual:@"photo2.jpg"]);

    CHECK(LPEvent(@"recursive", @"", 0));
    WAIT_FOR(host.table.photoCount == 2);
    CHECK([host.window.title isEqual:@"photo2.jpg"]);
    CHECK(LPEvent(@"recursive", @"", 0));
    WAIT_FOR(host.table.photoCount == 3);

    // Multi-window creation & teardown
    CHECK(appDelegate.windows.count == 1);
    LPHost *primary = host;
    CHECK(LPEvent(@"newWindow", @"", 0));
    CHECK(appDelegate.windows.count == 2);
    LPHost *secondWin = appDelegate.windows.lastObject;
    [secondWin.window close];
    CHECK(appDelegate.windows.count == 1);
    host = primary;
    appDelegate.active = primary;

    // A single file shows siblings. A later Finder selection wins over a
    // pending scan, and a folder refresh preserves the current path.
    LPOpen(@[second]);
    WAIT_FOR(host.table.photoCount == 2);
    CHECK([host.window.title isEqual:@"photo10.png"]);
    CHECK([NSFileManager.defaultManager copyItemAtURL:second toURL:[folder URLByAppendingPathComponent:@"a.png"] error:nil]);
    CHECK(LPEvent(@"changed", @"", 0));
    WAIT_FOR(host.table.photoCount == 3);
    CHECK([host.window.title isEqual:@"photo10.png"]);
    LPOpen(@[folder]);
    LPOpen(@[first, nested]);
    WAIT_FOR(host.table.photoCount == 2);
    CHECK(LPEvent(@"last", @"", 0));
    WAIT_FOR([host.pane.canvas.path.lastPathComponent isEqual:@"nested.png"]);
    CHECK([host.window.title isEqual:@"nested.png"]);

    // SVG rotation (90 -> 180 -> 270 -> 0 unwrap + undo) and intelligent context menus.
    BOOL (^menuHas)(NSMenu *, NSString *) = ^BOOL(NSMenu *m, NSString *cmd) {
        for (NSMenuItem *it in m.itemArray) if ([it.identifier isEqual:cmd]) return YES;
        return NO;
    };
    BOOL (^menuHasCleanSeps)(NSMenu *) = ^BOOL(NSMenu *m) {
        if (!m.numberOfItems) return NO;
        if (m.itemArray.firstObject.isSeparatorItem || m.itemArray.lastObject.isSeparatorItem) return NO;
        for (NSUInteger i = 1; i < m.itemArray.count; i++) {
            if (m.itemArray[i].isSeparatorItem && m.itemArray[i - 1].isSeparatorItem) return NO;
        }
        return YES;
    };

    NSURL *svgURL = [folder URLByAppendingPathComponent:@"vector.svg"];
    NSString *svgText = @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
                        @"<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"200\" height=\"100\" viewBox=\"0 0 200 100\">"
                        @"<defs><linearGradient id=\"g\"><stop offset=\"0%\" stop-color=\"red\"/></linearGradient></defs>"
                        @"<rect x=\"0\" y=\"0\" width=\"200\" height=\"100\" fill=\"url(#g)\"/>"
                        @"<rect x=\"0\" y=\"0\" width=\"40\" height=\"40\" fill=\"blue\"/>"
                        @"</svg>\n";
    CHECK([svgText writeToURL:svgURL atomically:YES encoding:NSUTF8StringEncoding error:nil]);
    CHECK(LPCanRotatePath(svgURL.path));
    NSMenu *svgMenu = LPContextMenu(svgURL.path);
    CHECK(menuHasCleanSeps(svgMenu));
    CHECK(menuHas(svgMenu, @"left") && menuHas(svgMenu, @"right") && menuHas(svgMenu, @"trash"));

    LPOpen(@[svgURL]);
    WAIT_FOR([host.window.title isEqual:@"vector.svg"] && [host.window.subtitle containsString:@"200 × 100"]);
    CHECK([appDelegate validateMenuItem:appDelegate.commands[@"right"]]);

    // 4 consecutive clockwise rotations -> 6 (90), 3 (180), 8 (270), 1 (clean unwrap)
    CHECK(LPEvent(@"right", @"", 0));
    WAIT_FOR([host.window.subtitle containsString:@"100 × 200"] && [host.info.string containsString:@"100 × 200"]);
    NSString *rot90 = [NSString stringWithContentsOfURL:svgURL encoding:NSUTF8StringEncoding error:nil];
    CHECK([rot90 containsString:@"data-redroom-orient=\"6\""] && ![rot90 containsString:@"xmlns=\"\""]);
    CHECK(LPEvent(@"right", @"", 0));
    WAIT_FOR([host.window.subtitle containsString:@"200 × 100"]);
    NSString *rot180 = [NSString stringWithContentsOfURL:svgURL encoding:NSUTF8StringEncoding error:nil];
    CHECK([rot180 containsString:@"data-redroom-orient=\"3\""]);
    CHECK(LPEvent(@"right", @"", 0));
    WAIT_FOR([host.window.subtitle containsString:@"100 × 200"]);
    CHECK(LPEvent(@"right", @"", 0));
    WAIT_FOR([host.window.subtitle containsString:@"200 × 100"]);
    NSString *rot360 = [NSString stringWithContentsOfURL:svgURL encoding:NSUTF8StringEncoding error:nil];
    CHECK(![rot360 containsString:@"data-redroom-orient"]);

    // Flip H then Undo restores clean unwrapped SVG.
    CHECK(LPEvent(@"flipH", @"", 0));
    NSString *flipped = [NSString stringWithContentsOfURL:svgURL encoding:NSUTF8StringEncoding error:nil];
    CHECK([flipped containsString:@"data-redroom-orient=\"2\""]);
    CHECK(LPEvent(@"undo", @"", 0));
    NSString *unflipped = [NSString stringWithContentsOfURL:svgURL encoding:NSUTF8StringEncoding error:nil];
    CHECK(![unflipped containsString:@"data-redroom-orient"]);

    // Rotate CCW then Undo restores 200x100 and unwraps cleanly.
    CHECK(LPEvent(@"left", @"", 0));
    WAIT_FOR([host.window.subtitle containsString:@"100 × 200"]);
    CHECK(LPEvent(@"undo", @"", 0));
    WAIT_FOR([host.window.subtitle containsString:@"200 × 100"]);
    NSString *undone = [NSString stringWithContentsOfURL:svgURL encoding:NSUTF8StringEncoding error:nil];
    CHECK(![undone containsString:@"data-redroom-orient"]);

    // Multi-select, bulk context menu, batch rotate + single undo, Compare mode, Strip EXIF + undo.
    NSString *p1 = first.path.stringByStandardizingPath, *p2 = second.path.stringByStandardizingPath;
    LPOpen(@[first, second]);
    WAIT_FOR(host.table.photoCount == 2);
    [host selectAllPhotos];
    CHECK(host.selectedIndices.count == 2);
    CHECK(!host.pane.bulkBar.hidden);
    NSMenu *bulkMenu = LPContextMenu(p1);
    CHECK(menuHas(bulkMenu, @"compare") && menuHas(bulkMenu, @"convert") && menuHas(bulkMenu, @"rename"));
    CHECK(LPEventData(@"right", LPEncodePaths(@[p1, p2]), 0));
    CHECK([appDelegate.commands[@"undo"].title isEqual:@"Undo Rotate"]);
    CHECK(LPEvent(@"undo", @"", 0));
    CHECK([appDelegate.commands[@"undo"].title isEqual:@"Undo"]);
    CHECK(LPEvent(@"compare", @"", 0));
    CHECK(host.pane.compareVisible && host.pane.compareView.active);
    [host.pane endCompare];
    CHECK(!host.pane.compareVisible);
    [host clearMultiSelection];
    CHECK(host.selectedIndices.count == 1 && host.pane.bulkBar.hidden);

    // Strip metadata + single undo on JPEG
    LPStripMetadataPaths(host, @[p1]);
    CHECK([appDelegate.commands[@"undo"].title isEqual:@"Undo Strip Metadata"]);
    CHECK(LPEvent(@"undo", @"", 0));
    CHECK([appDelegate.commands[@"undo"].title isEqual:@"Undo"]);

    // Real MKV (H.264+AAC) and WebM (VP9+Opus) Blood demuxer + VideoToolbox hardware thumb & playback.
    NSURL *mediaDir = [[folder URLByDeletingLastPathComponent] URLByAppendingPathComponent:@"media"];
    NSURL *mkvURL = [mediaDir URLByAppendingPathComponent:@"clip.mkv"];
    if ([NSFileManager.defaultManager fileExistsAtPath:mkvURL.path]) {
        NSUInteger mw = 0, mh = 0; double mdur = 0; NSString *mcodec = nil;
        CHECK(LPMKVProbeDimensions(mkvURL.path, &mw, &mh, &mdur, &mcodec));
        CHECK(mw == 320 && mh == 180 && mdur > 0.5 && [mcodec isEqualToString:@"V_MPEG4/ISO/AVC"]);
        LPImage *mkvThumb = LPDecodeMKVThumb(mkvURL.path);
        CHECK(mkvThumb && mkvThumb.image.isValid && mkvThumb.pixels.width == 320 && mkvThumb.pixels.height == 180);
        LPOpen(@[mkvURL]);
        WAIT_FOR(host.pane.canvas.videoHost.playingVideo);
        // Clean Apple-native video toolbar hides redundant zoom buttons, AirPlay (in HUD), Compress, and slideshow;
        // keeps PiP, Share, and Info, revealing the zoom pill dynamically once zoomed > 100%.
        CHECK(host.toolbarItems[@"zoomOut"].hidden && host.toolbarItems[@"zoom"].hidden && host.toolbarItems[@"zoomIn"].hidden);
        CHECK(host.toolbarItems[@"play"].hidden && host.toolbarItems[@"airplayCast"].hidden && host.toolbarItems[@"compress"].hidden);
        CHECK(!host.toolbarItems[@"togglePiP"].hidden && !host.toolbarItems[@"share"].hidden && !host.toolbarItems[@"info"].hidden);
        // Exercise hardware video zoom (zoomIn -> 135% reveals zoom pill, fit -> 1.0x hides it again).
        CHECK(LPEvent(@"zoomIn", @"", 0));
        CHECK(host.pane.canvas.videoHost.zoomScale > 1.3);
        CHECK(!host.toolbarItems[@"zoom"].hidden && [host.buttons[@"zoom"].title isEqual:@"135%"]);
        CHECK(LPEvent(@"fit", @"", 0));
        CHECK(host.toolbarItems[@"zoom"].hidden);
        CHECK(fabs(host.pane.canvas.videoHost.zoomScale - 1.0) < 0.01);
        CHECK([host.buttons[@"zoom"].title isEqual:@"Fit"]);
        // Plain Up/Down arrows must pass through for folder navigation (not swallowed for volume).
        NSEvent *downEv = [NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0
                           timestamp:0 windowNumber:0 context:nil characters:@"" charactersIgnoringModifiers:@""
                           isARepeat:NO keyCode:125];
        CHECK(![host.pane.canvas.videoHost handleKeyEvent:downEv]);
        // Exercise inline Trim toggle & Fit Window to Video without crashing or leaving modal state.
        CHECK(LPEvent(@"trimVideo", @"", 0));
        CHECK(LPEvent(@"trimVideo", @"", 0));
        CHECK(LPEvent(@"fitVideoWindow", @"", 0));
        CGImageRef frame = [host.pane.canvas.videoHost copyCurrentFrameImage];
        CHECK(frame != NULL && CGImageGetWidth(frame) == 320 && CGImageGetHeight(frame) == 180);
        CGImageRelease(frame);
        // Pause must stay paused through instant on-the-fly HLS AirPlay switch, with zero temp MP4 written.
        [host.pane.canvas.videoHost setPlaybackPlaying:NO];
        CHECK(![host.pane.canvas.videoHost isPlayingState]);
        [host.pane.canvas.videoHost triggerAirPlayOrRemux];
        // Wait for HLS server to start and swap to AVPlayer (keeping paused state!)
        [NSRunLoop.mainRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.35]];
        CHECK(![host.pane.canvas.videoHost isPlayingState]);
        for (NSString *tf in [NSFileManager.defaultManager contentsOfDirectoryAtPath:NSTemporaryDirectory() error:nil]) {
            CHECK(![tf hasPrefix:@"redroom-airplay-"]);
        }
        [host.pane.canvas stopMedia];
    }
    NSURL *webmURL = [mediaDir URLByAppendingPathComponent:@"clip.webm"];
    if ([NSFileManager.defaultManager fileExistsAtPath:webmURL.path]) {
        NSUInteger ww = 0, wh = 0; double wdur = 0; NSString *wcodec = nil;
        CHECK(LPMKVProbeDimensions(webmURL.path, &ww, &wh, &wdur, &wcodec));
        CHECK(ww == 320 && wh == 180 && wdur > 0.5 && [wcodec isEqualToString:@"V_VP9"]);
        LPImage *webmThumb = LPDecodeMKVThumb(webmURL.path);
        CHECK(webmThumb && webmThumb.image.isValid && webmThumb.pixels.width == 320 && webmThumb.pixels.height == 180);
        LPOpen(@[webmURL]);
        WAIT_FOR(host.pane.canvas.videoHost.playingVideo);
        // Side-by-side multi-video Watch (MKV + WebM simultaneously) + synced zoom + hover-only badges + close pane.
        if ([NSFileManager.defaultManager fileExistsAtPath:mkvURL.path]) {
            [host.pane beginCompare:@[mkvURL.path, webmURL.path]];
            CHECK(host.pane.compareVisible && host.pane.compareView.active && host.pane.compareView.tileCount == 2);
            // Filenames must stay hidden when not hovering.
            for (NSView *sv in host.pane.compareView.subviews) {
                if ([sv isKindOfClass:NSTextField.class]) CHECK(sv.alphaValue < 0.01);
            }
            CHECK(LPEvent(@"zoomIn", @"", 0));
            // Closing one pane in a 2-up split exits compare cleanly and opens the remaining video.
            [host.pane.compareView closeTileAtIndex:0];
            CHECK(!host.pane.compareVisible && !host.pane.compareView.active);
            WAIT_FOR(host.pane.canvas.videoHost.playingVideo);

            // Multi-window simultaneous video playback (Open in New Window).
            LPHost *primary = host;
            NSUInteger beforeWins = appDelegate.windows.count;
            CHECK(LPEventData(@"openInNewWindow", LPEncodePaths(@[mkvURL.path]), 0));
            WAIT_FOR(appDelegate.windows.count == beforeWins + 1);
            LPHost *secondWin = appDelegate.windows.lastObject;
            WAIT_FOR(secondWin.pane.canvas.videoHost.playingVideo);
            [secondWin.window performClose:nil];
            WAIT_FOR(appDelegate.windows.count == beforeWins);
            host = primary;
            appDelegate.active = primary;
        }
        [host.pane.canvas stopMedia];
    }
    NSURL *hevcURL = [mediaDir URLByAppendingPathComponent:@"hevc.mkv"];
    if ([NSFileManager.defaultManager fileExistsAtPath:hevcURL.path]) {
        NSUInteger hw = 0, hh = 0; double hdur = 0; NSString *hcodec = nil;
        CHECK(LPMKVProbeDimensions(hevcURL.path, &hw, &hh, &hdur, &hcodec));
        CHECK(hw == 320 && hh == 180 && [hcodec isEqualToString:@"V_MPEGH/ISO/HEVC"]);
        LPImage *hevcThumb = LPDecodeMKVThumb(hevcURL.path);
        CHECK(hevcThumb && hevcThumb.image.isValid && hevcThumb.pixels.width == 320 && hevcThumb.pixels.height == 180);
    }

    // MPEG-TS (.ts), AVI (.avi), FLV (.flv), Ogg/Opus (.opus), MP3 (.mp3) + playback controls + lossless MP4 remux.
    NSURL *tsURL = [mediaDir URLByAppendingPathComponent:@"clip.ts"];
    if ([NSFileManager.defaultManager fileExistsAtPath:tsURL.path]) {
        NSUInteger tw = 0, th = 0; double tdur = 0; NSString *tcodec = nil;
        CHECK(LPMKVProbeDimensions(tsURL.path, &tw, &th, &tdur, &tcodec));
        CHECK([tcodec isEqualToString:@"V_MPEG4/ISO/AVC"]);
        LPImage *tsThumb = LPDecodeMKVThumb(tsURL.path);
        CHECK(tsThumb && tsThumb.image.isValid && tsThumb.pixels.width == 320 && tsThumb.pixels.height == 180);
    }
    NSURL *aviURL = [mediaDir URLByAppendingPathComponent:@"clip.avi"];
    if ([NSFileManager.defaultManager fileExistsAtPath:aviURL.path]) {
        NSUInteger aw = 0, ah = 0; double adur = 0; NSString *acodec = nil;
        CHECK(LPMKVProbeDimensions(aviURL.path, &aw, &ah, &adur, &acodec));
        CHECK(aw == 320 && ah == 180 && [acodec isEqualToString:@"V_MJPEG"]);
        LPImage *aviThumb = LPDecodeMKVThumb(aviURL.path);
        CHECK(aviThumb && aviThumb.image.isValid && aviThumb.pixels.width == 320 && aviThumb.pixels.height == 180);
    }
    NSURL *flvURL = [mediaDir URLByAppendingPathComponent:@"clip.flv"];
    if ([NSFileManager.defaultManager fileExistsAtPath:flvURL.path]) {
        NSUInteger fw = 0, fh = 0; double fdur = 0; NSString *fcodec = nil;
        CHECK(LPMKVProbeDimensions(flvURL.path, &fw, &fh, &fdur, &fcodec));
        CHECK([fcodec isEqualToString:@"V_MPEG4/ISO/AVC"]);
        LPImage *flvThumb = LPDecodeMKVThumb(flvURL.path);
        CHECK(flvThumb && flvThumb.image.isValid && flvThumb.pixels.width == 320 && flvThumb.pixels.height == 180);
    }
    NSURL *opusURL = [mediaDir URLByAppendingPathComponent:@"tone.opus"];
    if ([NSFileManager.defaultManager fileExistsAtPath:opusURL.path]) {
        NSUInteger ow = 0, oh = 0; double odur = 0; NSString *ocodec = nil;
        CHECK(LPMKVProbeDimensions(opusURL.path, &ow, &oh, &odur, &ocodec));
        CHECK([ocodec isEqualToString:@"A_OPUS"] && odur > 0.5);
        LPOpen(@[opusURL]);
        WAIT_FOR(host.pane.canvas.videoHost.playingVideo && host.pane.canvas.videoHost.isAudioOnly);
        [host.pane.canvas stopMedia];
    }
    NSURL *mp3URL = [mediaDir URLByAppendingPathComponent:@"tone.mp3"];
    if ([NSFileManager.defaultManager fileExistsAtPath:mp3URL.path]) {
        LPImage *mp3Thumb = LPDecodeAudioThumb(mp3URL.path);
        CHECK(mp3Thumb && mp3Thumb.image.isValid && mp3Thumb.duration > 0.5);
        LPOpen(@[mp3URL]);
        WAIT_FOR(host.pane.canvas.videoHost.playingVideo && host.pane.canvas.videoHost.isAudioOnly);
        // Audio mode hides zoom, PiP, and Compress, keeping AirPlay visible.
        CHECK(host.toolbarItems[@"zoom"].hidden && host.toolbarItems[@"togglePiP"].hidden && host.toolbarItems[@"compress"].hidden);
        CHECK(!host.toolbarItems[@"airplayCast"].hidden);
        [host.pane.canvas stopMedia];
    }

    // Float on top & lossless MKV -> MP4 remux
    CHECK(LPEvent(@"floatTop", @"", 0));
    CHECK(host.window.level == NSFloatingWindowLevel);
    CHECK(LPEvent(@"floatTop", @"", 0));
    CHECK(host.window.level == NSNormalWindowLevel);

    if ([NSFileManager.defaultManager fileExistsAtPath:mkvURL.path]) {
        NSURL *remuxed = [mediaDir URLByAppendingPathComponent:@"clip.mp4"];
        LPRemuxToMP4(host, mkvURL.path);
        WAIT_FOR([NSFileManager.defaultManager fileExistsAtPath:remuxed.path] && host.pane.exportChipVisible);
        [host.pane dismissExportChip];
        AVURLAsset *mp4Asset = [AVURLAsset URLAssetWithURL:remuxed options:nil];
        CHECK(CMTimeGetSeconds(mp4Asset.duration) > 0.5 && [mp4Asset tracksWithMediaType:AVMediaTypeVideo].count == 1);

        // Compress to Target Size: JPEG, AVIF, PNG (auto-resize), JPEG XL, WebP, MP4, and MKV.
        NSURL *cmpImg = [mediaDir URLByAppendingPathComponent:@"photo-30KB.jpg"];
        uint64_t imgOutBytes = 0;
        CHECK(LPCompressImageToTarget(second.path, cmpImg, @"public.jpeg", 30 * 1024, YES, &imgOutBytes));
        CHECK(imgOutBytes > 0 && imgOutBytes <= 30 * 1024);
        NSImage *decImg = [[NSImage alloc] initWithContentsOfURL:cmpImg];
        CHECK(decImg.isValid);

        NSURL *cmpAvif = [mediaDir URLByAppendingPathComponent:@"photo-30KB.avif"];
        uint64_t avifBytes = 0;
        CHECK(LPCompressImageToTarget(second.path, cmpAvif, @"public.avif", 30 * 1024, YES, &avifBytes));
        CHECK(avifBytes > 0 && avifBytes <= 30 * 1024);

        NSURL *cmpPng = [mediaDir URLByAppendingPathComponent:@"photo-40KB.png"];
        uint64_t pngBytes = 0;
        CHECK(LPCompressImageToTarget(second.path, cmpPng, @"public.png", 40 * 1024, YES, &pngBytes));
        CHECK(pngBytes > 0 && pngBytes <= 40 * 1024);

        if (access("/opt/homebrew/bin/cjxl", X_OK) == 0) {
            NSURL *cmpJxl = [mediaDir URLByAppendingPathComponent:@"photo-30KB.jxl"];
            uint64_t jxlBytes = 0;
            CHECK(LPCompressImageToTarget(second.path, cmpJxl, @"public.jpeg-xl", 30 * 1024, YES, &jxlBytes));
            CHECK(jxlBytes > 0 && jxlBytes <= 30 * 1024);
        }
        if (access("/opt/homebrew/bin/cwebp", X_OK) == 0) {
            NSURL *cmpWebp = [mediaDir URLByAppendingPathComponent:@"photo-30KB.webp"];
            uint64_t webpBytes = 0;
            CHECK(LPCompressImageToTarget(second.path, cmpWebp, @"org.webmproject.webp", 30 * 1024, YES, &webpBytes));
            CHECK(webpBytes > 0 && webpBytes <= 30 * 1024);
        }

        NSURL *cmpMp4 = [mediaDir URLByAppendingPathComponent:@"clip-150KB.mp4"];
        uint64_t vidOutBytes = 0;
        CHECK(LPCompressVideoToTarget(remuxed.path, cmpMp4, 150 * 1024, NO, NO, nil, &vidOutBytes));
        CHECK(vidOutBytes > 0 && vidOutBytes <= 150 * 1024);
        AVURLAsset *cmpAsset = [AVURLAsset URLAssetWithURL:cmpMp4 options:nil];
        CHECK(CMTimeGetSeconds(cmpAsset.duration) > 0.5 && [cmpAsset tracksWithMediaType:AVMediaTypeVideo].count == 1);

        NSURL *cmpMkv = [mediaDir URLByAppendingPathComponent:@"mkv-150KB.mp4"];
        uint64_t mkvOutBytes = 0;
        CHECK(LPCompressVideoToTarget(mkvURL.path, cmpMkv, 150 * 1024, YES, YES, nil, &mkvOutBytes));
        CHECK(mkvOutBytes > 0 && mkvOutBytes <= 150 * 1024);

        // Context menu shows Compress to Size on photos and MKV, omits it on audio-only MP3.
        CHECK(menuHas(LPContextMenu(first.path), @"compress"));
        CHECK(menuHas(LPContextMenu(mkvURL.path), @"compress"));
        if ([NSFileManager.defaultManager fileExistsAtPath:mp3URL.path]) {
            CHECK(!menuHas(LPContextMenu(mp3URL.path), @"compress"));
        }
    }

    // Non-rotatable format (GIF) omits Rotate from context menu and disables it in menu bar.
    NSURL *gifURL = [folder URLByAppendingPathComponent:@"tiny.gif"];
    const uint8_t gifBytes[] = {
        0x47,0x49,0x46,0x38,0x39,0x61, 0x01,0x00, 0x01,0x00, 0x80,0x00,0x00,
        0x00,0x00,0x00, 0xFF,0xFF,0xFF, 0x2C, 0x00,0x00,0x00,0x00, 0x01,0x00,0x01,0x00, 0x00,
        0x02,0x02,0x44,0x01,0x00, 0x3B
    };
    CHECK([[NSData dataWithBytes:gifBytes length:sizeof(gifBytes)] writeToURL:gifURL atomically:YES]);
    CHECK(!LPCanRotatePath(gifURL.path));
    NSMenu *gifMenu = LPContextMenu(gifURL.path);
    CHECK(menuHasCleanSeps(gifMenu));
    CHECK(!menuHas(gifMenu, @"left") && !menuHas(gifMenu, @"right"));
    CHECK(menuHas(gifMenu, @"copy") && menuHas(gifMenu, @"rename") && menuHas(gifMenu, @"trash"));
    LPOpen(@[gifURL]);
    WAIT_FOR([host.window.title isEqual:@"tiny.gif"]);
    CHECK(![appDelegate validateMenuItem:appDelegate.commands[@"right"]]);
    CHECK([appDelegate validateMenuItem:appDelegate.commands[@"rename"]]);

    // 3-way split view: closing one tile drops to 2 tiles; closing another exits compare cleanly.
    [host.pane beginCompare:@[first.path, second.path, nested.path]];
    CHECK(host.pane.compareVisible && host.pane.compareView.tileCount == 3);
    for (NSView *sv in host.pane.compareView.subviews) {
        if ([sv isKindOfClass:NSTextField.class]) CHECK(sv.alphaValue < 0.01);
    }
    [host.pane.compareView closeTileAtIndex:1];
    CHECK(host.pane.compareVisible && host.pane.compareView.tileCount == 2);
    [host.pane.compareView closeTileAtIndex:0];
    CHECK(!host.pane.compareVisible);

    // Quick-action recursive folder expansion via getattrlistbulk() skips hidden files & bundles.
    NSArray<NSString *> *expanded = LPExpandURLsToMediaPaths(@[folder], YES, 1000);
    CHECK(expanded.count >= 3);
    BOOL foundHidden = NO, foundPkg = NO;
    for (NSString *ep in expanded) {
        if ([ep containsString:@".hidden"]) foundHidden = YES;
        if ([ep containsString:@".app/"]) foundPkg = YES;
    }
    CHECK(!foundHidden && !foundPkg);
    NSMenu *folderMenu = LPFolderContextMenu(expanded, @"Folder");
    CHECK(menuHas(folderMenu, @"compress") && menuHas(folderMenu, @"convert"));

    // Read-only folder omits mutating actions (Rotate, Rename, Move, Trash) while keeping Copy/Reveal/Copy to Folder.
    NSURL *roDir = [folder URLByAppendingPathComponent:@"Locked"];
    CHECK([NSFileManager.defaultManager createDirectoryAtURL:roDir withIntermediateDirectories:YES attributes:nil error:nil]);
    NSURL *roImg = [roDir URLByAppendingPathComponent:@"locked.jpg"];
    CHECK([NSFileManager.defaultManager copyItemAtURL:first toURL:roImg error:nil]);
    CHECK([NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0444} ofItemAtPath:roImg.path error:nil]);
    CHECK([NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0555} ofItemAtPath:roDir.path error:nil]);
    NSMenu *roMenu = LPContextMenu(roImg.path);
    CHECK(menuHasCleanSeps(roMenu));
    CHECK(menuHas(roMenu, @"copy") && menuHas(roMenu, @"reveal") && menuHas(roMenu, @"copyTo"));
    CHECK(!menuHas(roMenu, @"left") && !menuHas(roMenu, @"right") && !menuHas(roMenu, @"rename") &&
          !menuHas(roMenu, @"moveTo") && !menuHas(roMenu, @"trash"));
    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0755} ofItemAtPath:roDir.path error:nil];
    [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0644} ofItemAtPath:roImg.path error:nil];

    // v1.14.0 craft checks: document proxy icon, shortcut sheet, export result chip, Sparkle appcast parser.
    LPOpen(@[first]);
    WAIT_FOR([host.window.title isEqual:@"photo2.jpg"]);
    CHECK(host.window.representedURL != nil && [host.window.representedURL.path isEqual:first.path.stringByStandardizingPath]);

    CHECK(!host.pane.shortcutSheetVisible);
    [host.pane toggleShortcutSheet];
    CHECK(host.pane.shortcutSheetVisible);
    [host.pane dismissShortcutSheet];
    CHECK(!host.pane.shortcutSheetVisible);

    [host.pane showExportChipForURL:first summary:@"photo2.jpg · 42 KB"];
    [host.pane layoutSubtreeIfNeeded];
    [host.pane dismissExportChip];

    // Sparkle RSS appcast parser check (standard Sparkle 2 XML format + HTML release notes stripping).
    NSString *sampleAppcast =
        @"<?xml version=\"1.0\" encoding=\"utf-8\"?>"
        @"<rss version=\"2.0\" xmlns:sparkle=\"http://www.andymatuschak.org/xml-namespaces/sparkle\">"
        @"<channel><title>Redroom</title><item>"
        @"<title>Version 1.15.0</title>"
        @"<sparkle:version>21</sparkle:version>"
        @"<sparkle:shortVersionString>1.15.0</sparkle:shortVersionString>"
        @"<sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>"
        @"<description><![CDATA[<ul><li>Faster startup</li><li>Crisper waveforms</li></ul>]]></description>"
        @"<enclosure url=\"https://github.com/laurentiusco/redroom/releases/download/v1.15.0/Redroom-1.15.0-macos-arm64.zip\" "
        @"length=\"432100\" type=\"application/octet-stream\" sparkle:sha256=\"deadbeef\" />"
        @"</item></channel></rss>";
    NSString *pVer = nil, *pBld = nil, *pMinOS = nil, *pUrl = nil, *pSha = nil, *pNotes = nil;
    uint64_t pLen = 0;
    CHECK(LPParseAppcastData([sampleAppcast dataUsingEncoding:NSUTF8StringEncoding],
                             &pVer, &pBld, &pMinOS, &pUrl, &pSha, &pLen, &pNotes));
    CHECK([pVer isEqualToString:@"1.15.0"] && [pBld isEqualToString:@"21"] && [pMinOS isEqualToString:@"15.0"]);
    CHECK(pLen == 432100 && [pSha isEqualToString:@"deadbeef"]);
    CHECK([pUrl containsString:@"Redroom-1.15.0-macos-arm64.zip"]);
    CHECK([pNotes containsString:@"Faster startup"] && ![pNotes containsString:@"<li>"]);
    CHECK(appDelegate.commands[@"checkUpdates"] != nil && appDelegate.commands[@"autoCheckUpdates"] != nil);

    // CastV2 protobuf wire encode/decode round-trip + menu/icon checks
    NSString *castJson = @"{\"type\":\"LOAD\",\"requestId\":42,\"media\":{\"hlsSegmentFormat\":\"fmp4\"}}";
    NSData *castFrame = LPCastEncodeMessage(@"sender-redroom", @"web-1", @"urn:x-cast:com.google.cast.media", castJson);
    CHECK(castFrame.length > 4);
    const uint8_t *cf = (const uint8_t *)castFrame.bytes;
    uint32_t flen = ((uint32_t)cf[0] << 24) | ((uint32_t)cf[1] << 16) | ((uint32_t)cf[2] << 8) | cf[3];
    CHECK(flen == castFrame.length - 4);
    NSString *dSrc = nil, *dDst = nil, *dNs = nil, *dPay = nil;
    CHECK(LPCastDecodeMessage(cf + 4, flen, &dSrc, &dDst, &dNs, &dPay));
    CHECK([dSrc isEqualToString:@"sender-redroom"] && [dDst isEqualToString:@"web-1"]);
    CHECK([dNs isEqualToString:@"urn:x-cast:com.google.cast.media"] && [dPay isEqualToString:castJson]);
    CHECK(LPCastGlyphImage(NO).isValid && LPCastGlyphImage(YES).isValid);
    CHECK(appDelegate.commands[@"castChromecast"] != nil);
    CHECK(LPCastManager.shared != nil);
}

// Exercise the actual window controllers without registering Finder services,
// activating a foreground app or opening a user's saved session.
uint8_t redroom_smoke(uint64_t handle) {
    alarm(45);
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSApp.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        appDelegate = [LPApp new];
        appDelegate.windows = [NSMutableArray array];
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"includeSubfolders"];
        [NSUserDefaults.standardUserDefaults setBool:NO forKey:@"sidebarCollapsed"];
        [NSUserDefaults.standardUserDefaults setBool:NO forKey:@"sortDescending"];
        [NSUserDefaults.standardUserDefaults setBool:NO forKey:@"showHud"];
        [NSUserDefaults.standardUserDefaults setObject:@"dark" forKey:@"background"];
        host = [LPHost new];
        host.handle = handle;
        [appDelegate.windows addObject:host];
        appDelegate.active = host;
        [host prepareWindow:YES];
        [host.window.contentView layoutSubtreeIfNeeded];
        CheckWindow([NSURL fileURLWithPath:NSProcessInfo.processInfo.arguments.lastObject]);
        [host stopWatch];
        appDelegate = nil;
        host = nil;
        fprintf(stderr, "Redroom window checks passed\n");
    }
    return 0;
}
