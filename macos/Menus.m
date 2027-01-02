#import "Window.h"

NSImage *LPSymbol(NSString *symbol) {
    static NSMutableDictionary<NSString *, NSImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionaryWithCapacity:24]; });
    NSImage *img = cache[symbol];
    if (!img) {
        img = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
        if (img) cache[symbol] = img;
    }
    return img;
}

static NSMenuItem *Command(NSString *title, NSString *command, NSString *shortcut, id target) {
    NSEventModifierFlags flags = 0;
    if ([shortcut containsString:@"⌘"]) flags |= NSEventModifierFlagCommand;
    if ([shortcut containsString:@"⇧"]) flags |= NSEventModifierFlagShift;
    if ([shortcut containsString:@"⌃"]) flags |= NSEventModifierFlagControl;
    if ([shortcut containsString:@"⌥"]) flags |= NSEventModifierFlagOption;
    NSString *key = shortcut.length ? [shortcut substringFromIndex:shortcut.length - 1] : @"";
    NSDictionary *special = @{@"←": @"\uF702", @"→": @"\uF703", @"↖": @"\uF729", @"↘": @"\uF72B", @"⌫": @"\b"};
    BOOL native = [command hasSuffix:@":"];
    SEL action = native ? NSSelectorFromString(command) : @selector(send:);
    NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:title action:action keyEquivalent:special[key] ?: key];
    item.identifier = command;
    item.keyEquivalentModifierMask = flags;
    if (!native) item.target = target;
    return item;
}

void redroom_menu(TEXT(parent), TEXT(name), TEXT(label), TEXT(key)) {
    NSString *group = STRING(parent), *command = STRING(name), *title = STRING(label);
    NSMenu *menu = appDelegate.menus[group];
    if (!command.length) { [menu addItem:NSMenuItem.separatorItem]; return; }
    if ([command hasPrefix:@">"]) {
        NSString *identifier = [command substringFromIndex:1];
        NSMenu *sub = [[NSMenu alloc] initWithTitle:title];
        appDelegate.menus[identifier] = sub;
        NSMenuItem *item = [menu addItemWithTitle:title action:NULL keyEquivalent:@""];
        item.submenu = sub;
        if ([identifier isEqual:@"services"]) NSApp.servicesMenu = sub;
        if ([identifier isEqual:@"window"]) NSApp.windowsMenu = sub;
        if ([identifier isEqual:@"photos"]) sub.delegate = (id)appDelegate;
        return;
    }
    NSMenuItem *item = Command(title, command, STRING(key), appDelegate);
    [menu addItem:item];
    if (![group isEqual:@"zoom"] && ![group isEqual:@"recent"]) appDelegate.commands[command] = item;
}

void redroom_tool(TEXT(name), TEXT(label), TEXT(symbol)) {
    NSString *command = STRING(name);
    if ([command isEqual:@"space"]) { [host.order addObject:NSToolbarFlexibleSpaceItemIdentifier]; return; }
    [host.order addObject:command];
    NSButton *button;
    if ([command isEqual:@"zoom"]) {
        button = [NSButton buttonWithTitle:@"Fit" target:host action:@selector(send:)];
        button.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium];
        [button.widthAnchor constraintGreaterThanOrEqualToConstant:60].active = YES;
    } else {
        button = [NSButton buttonWithImage:LPSymbol(STRING(symbol)) target:host action:@selector(send:)];
        button.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:15 weight:NSFontWeightMedium];
        [button.widthAnchor constraintGreaterThanOrEqualToConstant:36].active = YES;
    }
    button.bezelStyle = NSBezelStyleToolbar;
    button.bordered = YES;
    button.refusesFirstResponder = YES;
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:30].active = YES;
    button.identifier = command;
    button.toolTip = STRING(label);
    [button setAccessibilityLabel:button.toolTip];
    host.buttons[command] = button;
}

@implementation LPHost (Menus)
- (void)attachToolbar {
    NSToolbar *toolbar = [[NSToolbar alloc] initWithIdentifier:@"RedroomToolbar"];
    toolbar.delegate = (id)self;
    toolbar.displayMode = NSToolbarDisplayModeIconOnly;
    self.window.toolbar = toolbar;
    LPUpdateToolbarForContext(self);
}
- (NSArray *)toolbarAllowedItemIdentifiers:(NSToolbar *)toolbar { return self.order; }
- (NSArray *)toolbarDefaultItemIdentifiers:(NSToolbar *)toolbar { return self.order; }
- (NSToolbarItem *)toolbar:(NSToolbar *)toolbar itemForItemIdentifier:(NSString *)identifier
 willBeInsertedIntoToolbar:(BOOL)inserted {
    NSToolbarItem *item = [[NSToolbarItem alloc] initWithItemIdentifier:identifier];
    NSButton *button = self.buttons[identifier];
    item.label = button.toolTip;
    item.toolTip = button.toolTip;
    item.view = button;
    item.autovalidates = NO;
    self.toolbarItems[identifier] = item;
    return item;
}
@end

void LPZoomLabel(NSString *text) { host.buttons[@"zoom"].title = text; }

void LPUpdateToolbarForContext(LPHost *target) {
    if (!target || !target.toolbarItems.count) return;
    NSUInteger count = target.table.photoCount;
    BOOL hasPhoto = count > 0;
    BOOL grid = target.pane.gridVisible;
    BOOL playingMedia = target.pane.canvas.videoHost.playingVideo;
    BOOL isStream = playingMedia && (!hasPhoto || LPIsStreamURL(target.current));
    BOOL isAudio = (hasPhoto && LPIsAudioPath(target.current)) || (playingMedia && target.pane.canvas.videoHost.isAudioOnly);
    BOOL isVideo = (hasPhoto && LPIsVideoPath(target.current)) || (playingMedia && !isAudio);
    BOOL isMedia = isVideo || isAudio;

    LPVideoHostView *vh = target.pane.canvas.videoHost;
    BOOL casting = vh.isAirPlayCasting || vh.isChromecastCasting;
    BOOL hasCastDevs = [[LPCastManager shared] hasDevices];
    BOOL zoomedVideo = isVideo && !isAudio && vh && vh.zoomScale > 1.005;

    BOOL showGrid     = hasPhoto && count > 1;
    BOOL showZoomBtns = hasPhoto && !isMedia;
    BOOL showZoomPill = hasPhoto && ((!isMedia) || grid || zoomedVideo);
    BOOL showPiP      = isVideo && !isAudio && !grid;
    // On video, AirPlay/Cast live directly in the bottom video HUD (no duplicate toolbar icon);
    // on audio, keep Cast in the toolbar; on photos, show it when actively casting or a TV is detected.
    BOOL showAirPlay  = hasPhoto && !grid && (isAudio || (!isVideo && (casting || (vh && vh.hasAirPlayRoutes) || hasCastDevs)));
    BOOL showCompress = hasPhoto && !isMedia && !isStream && !grid;
    BOOL showPlay     = hasPhoto && !isMedia && !grid && count > 1;
    BOOL showShare    = hasPhoto && !isStream;
    BOOL showInfo     = hasPhoto && !isStream;

    const struct { const char *k; BOOL show; } vis[] = {
        {"grid", showGrid}, {"zoomOut", showZoomBtns}, {"zoom", showZoomPill}, {"zoomIn", showZoomBtns},
        {"togglePiP", showPiP}, {"airplayCast", showAirPlay}, {"compress", showCompress},
        {"play", showPlay}, {"share", showShare}, {"info", showInfo},
    };
    for (size_t i = 0; i < sizeof(vis) / sizeof(vis[0]); i++) {
        NSString *key = LPS(vis[i].k);
        BOOL show = vis[i].show;
        NSToolbarItem *item = target.toolbarItems[key];
        if (@available(macOS 15.0, *)) {
            if (item && item.hidden != !show) item.hidden = !show;
        }
        NSButton *btn = target.buttons[key];
        if (btn) btn.enabled = show;
    }
    NSButton *airBtn = target.buttons[LPS("airplayCast")];
    if (airBtn) {
        BOOL gcast = vh && vh.isChromecastCasting;
        airBtn.image = gcast ? LPCastGlyphImage(YES) : LPSymbol(LPS(isAudio ? "airplayaudio" : "airplayvideo"));
        airBtn.contentTintColor = casting ? NSColor.controlAccentColor : nil;
        airBtn.alphaValue = (casting || !vh || vh.hasAirPlayRoutes || hasCastDevs) ? 1.0 : 0.6;
        NSString *airTip = LPS(gcast ? "Chromecast active — click to switch or disconnect"
                               : (casting ? "AirPlay active — click to switch or disconnect"
                               : (isMedia ? "AirPlay / Cast" : "Cast Photo / Slideshow to TV")));
        if (![airBtn.toolTip isEqualToString:airTip]) {
            airBtn.toolTip = airTip;
            target.toolbarItems[LPS("airplayCast")].toolTip = airTip;
        }
    }
}

void redroom_controls(TEXT(undo), uint64_t flags, TEXT(sort), int64_t seconds, TEXT(bg)) {
    BOOL playing = (flags & LP_CTRL_PLAYING) != 0;
    BOOL recursive = (flags & LP_CTRL_RECURSIVE) != 0;
    BOOL info = (flags & LP_CTRL_INFO) != 0;
    BOOL reverse = (flags & LP_CTRL_REVERSE) != 0;
    BOOL hud = (flags & LP_CTRL_HUD) != 0;
    BOOL lockZoom = (flags & LP_CTRL_LOCK_ZOOM) != 0;
    BOOL grid = (flags & LP_CTRL_GRID) != 0;

    if (host.inspector.collapsed == info) {
        host.inspector.collapsed = !info;
        if (info && host.pane.canvas.photo.image) {
            LPHost *target = host;
            LPComputeHistogram(host.pane.canvas.photo.image, ^(NSData *bins) { [target.histogram updateWithBins:bins]; });
        }
    }

    NSString *gridTip = LPS(grid ? "Single View (G)" : "Grid View (G)");
    host.buttons[@"grid"].image = LPSymbol(grid ? @"rectangle" : @"square.grid.2x2");
    host.buttons[@"grid"].toolTip = gridTip;
    host.toolbarItems[@"grid"].toolTip = gridTip;
    host.pane.playing = playing;
    NSButton *playBtn = host.buttons[@"play"];
    NSString *playTip = LPS(playing ? "Pause Slideshow (P)" : "Play Slideshow (P)");
    playBtn.image = LPSymbol(playing ? @"pause.fill" : @"play.fill");
    playBtn.toolTip = playTip;
    host.toolbarItems[@"play"].toolTip = playTip;
    [playBtn setAccessibilityLabel:playTip];
    NSString *infoTip = LPS(info ? "Hide Info (⌘I)" : "Show Info (⌘I)");
    host.buttons[@"info"].toolTip = infoTip;
    host.toolbarItems[@"info"].toolTip = infoTip;
    LPUpdateToolbarForContext(host);

    if (appDelegate.active && appDelegate.active != host) return;

    NSDictionary<NSString *, NSMenuItem *> *commands = appDelegate.commands;
    commands[@"undo"].title = undoLength ? STRING(undo) : @"Undo";
    commands[@"undo"].enabled = undoLength != 0;
    commands[@"recursive"].state = recursive;
    commands[@"reverse"].state = reverse;
    commands[@"info"].title = info ? @"Hide Info" : @"Show Info";
    commands[@"hud"].title = hud ? @"Hide Exposure Overlay" : @"Show Exposure Overlay";
    commands[@"lockZoom"].state = lockZoom;
    commands[@"grid"].state = grid;
    commands[@"floatTop"].state = (host.window.level == NSFloatingWindowLevel);
    commands[@"autoPlayNext"].state = [NSUserDefaults.standardUserDefaults boolForKey:@"autoPlayNext"];
    commands[@"multiPlayer"].state = [NSUserDefaults.standardUserDefaults boolForKey:@"multiVideoPlayer"];
    commands[LPS("onlineSubtitles")].state = [NSUserDefaults.standardUserDefaults boolForKey:LPS("onlineSubtitlesEnabled")];
    commands[LPS("autoCheckUpdates")].state = LPAutoCheckUpdatesEnabled();
    commands[@"play"].title = playing ? @"Pause Slideshow" : @"Play Slideshow";
    if (LPIsPhotoURI(host.current)) {
        commands[@"favorite"].state = LPPhotoIsFavorite(host.current);
    } else {
        commands[@"favorite"].state = NSControlStateValueOff;
    }

    NSString *sortStr = STRING(sort);
    for (NSMenuItem *item in appDelegate.menus[@"sort"].itemArray) {
        if ([item.identifier isEqual:@"reverse"]) item.state = reverse;
        else if (item.identifier.length) item.state = [item.identifier isEqual:sortStr];
    }
    NSString *bgStr = STRING(bg);
    NSDictionary *bgIds = @{@"bgDark": @"dark", @"bgBlack": @"black", @"bgLight": @"light", @"bgChecker": @"checker"};
    for (NSMenuItem *item in appDelegate.menus[@"bg"].itemArray) {
        NSString *val = bgIds[item.identifier];
        if (val) item.state = [val isEqual:bgStr];
    }
    NSString *duration = [NSString stringWithFormat:@"time%lld", seconds];
    for (NSMenuItem *item in appDelegate.menus[@"duration"].itemArray) item.state = [item.identifier isEqual:duration];
}

static __attribute__((noinline)) void AddItemObj(NSMenu *menu, LPHost *target, id obj, NSString *title, const char *name, const char *symbol) {
    NSMenuItem *item = Command(title, LPS(name), @"", target);
    item.image = LPSymbol(LPS(symbol));
    item.representedObject = obj;
    [menu addItem:item];
}

static __attribute__((noinline)) void AddItemC(NSMenu *menu, LPHost *target, id obj, const char *title, const char *name, const char *symbol) {
    AddItemObj(menu, target, obj, LPS(title), name, symbol);
}

static void AddSeparator(NSMenu *menu) {
    if (menu.numberOfItems > 0 && !menu.itemArray.lastObject.isSeparatorItem)
        [menu addItem:NSMenuItem.separatorItem];
}

NSMenu *LPFolderContextMenu(NSArray<NSString *> *paths, NSString *title) {
    if (!paths.count) return nil;
    LPHost *target = host;
    NSMenu *menu = [NSMenu new];
    NSMenuItem *hdr = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"%@  (%lu items)", title ?: @"Folder", (unsigned long)paths.count]
                                                 action:NULL keyEquivalent:@""];
    hdr.enabled = NO;
    [menu addItem:hdr];
    AddSeparator(menu);
    NSUInteger imgs = 0, vids = 0;
    for (NSString *p in paths) {
        if (LPIsVideoPath(p)) vids++;
        else if (!LPIsAudioPath(p)) imgs++;
    }
    if (imgs + vids >= 2 && imgs + vids <= 4) {
        AddItemC(menu, target, paths, imgs == 0 ? "Watch Videos Side by Side" : "Compare Side by Side",
                 "compare", "rectangle.split.2x1");
    }
    if (imgs + vids > 0) {
        AddItemObj(menu, target, paths, [NSString stringWithFormat:@"Convert / Change File Type (%lu)…", (unsigned long)(imgs + vids)],
                   "convert", "arrow.triangle.2.circlepath");
        AddItemObj(menu, target, paths, [NSString stringWithFormat:@"Compress Folder to Size (%lu)…", (unsigned long)(imgs + vids)],
                   "compress", "doc.zipper");
    }
    if (paths.count <= 4) AddItemC(menu, target, paths, "Open in New Windows", "openInNewWindow", "macwindow.badge.plus");
    return menu;
}

NSMenu *LPContextMenuForPaths(NSArray<NSString *> *paths) {
    if (!paths.count) return nil;
    if (paths.count == 1) return LPContextMenu(paths[0]);
    LPHost *target = host;
    NSUInteger n = paths.count, imgs = 0, vids = 0, rot = 0, strip = 0, readDisk = 0, modDisk = 0, phFav = 0, phDel = 0;
    for (NSString *p in paths) {
        if (LPIsVideoPath(p)) vids++;
        else if (!LPIsAudioPath(p)) imgs++;
        if (LPCanRotatePath(p)) rot++;
        if (LPCanStripPath(p)) strip++;
        if (LPCanReadDiskFile(p)) readDisk++;
        if (LPCanModifyDiskFile(p)) modDisk++;
        if (LPIsPhotoURI(p) && LPPhotoCanFavorite(p)) phFav++;
        if (LPIsPhotoURI(p) && LPPhotoCanDelete(p)) phDel++;
    }
    NSMenu *menu = [NSMenu new];
    NSMenuItem *hdr = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"%lu Items Selected", (unsigned long)n]
                                                 action:NULL keyEquivalent:@""];
    hdr.enabled = NO;
    [menu addItem:hdr];
    AddSeparator(menu);

    if (imgs + vids >= 2 && imgs + vids <= 4) {
        if (imgs == 0)
            AddItemObj(menu, target, paths, [NSString stringWithFormat:@"Watch %lu Videos Side by Side", (unsigned long)vids],
                       "compare", "rectangle.split.2x1");
        else
            AddItemC(menu, target, paths, "Compare Side by Side", "compare", "rectangle.split.2x1");
    }
    if (n <= 4)
        AddItemC(menu, target, paths, "Open in New Windows", "openInNewWindow", "macwindow.badge.plus");
    if (imgs > 0)
        AddItemObj(menu, target, paths, [NSString stringWithFormat:@"Convert / Resize %lu Images…", (unsigned long)imgs],
                   "convert", "arrow.triangle.2.circlepath");
    if (imgs + vids > 0)
        AddItemObj(menu, target, paths, [NSString stringWithFormat:@"Compress %lu Items to Size…", (unsigned long)(imgs + vids)],
                   "compress", "doc.zipper");
    if (rot > 0) {
        AddSeparator(menu);
        AddItemC(menu, target, paths, "Rotate Left", "left", "rotate.left");
        AddItemC(menu, target, paths, "Rotate Right", "right", "rotate.right");
        AddItemC(menu, target, paths, "Flip Horizontal", "flipH", "arrow.left.and.right.righttriangle.left.righttriangle.right");
        AddItemC(menu, target, paths, "Flip Vertical", "flipV", "arrow.up.and.down.righttriangle.up.righttriangle.down");
    }
    if (strip > 0) AddItemC(menu, target, paths, "Strip EXIF & GPS", "stripMeta", "location.slash");
    if (phFav > 0) AddItemC(menu, target, paths, "Toggle Favorite", "favorite", "heart");

    AddSeparator(menu);
    if (modDisk >= 2)
        AddItemObj(menu, target, paths, [NSString stringWithFormat:@"Batch Rename %lu Files…", (unsigned long)modDisk], "rename", "pencil");
    if (readDisk > 0) {
        AddItemC(menu, target, paths, "Copy Paths", "copyPath", "doc.on.clipboard");
        AddItemC(menu, target, paths, "Copy to Folder…", "copyTo", "folder.badge.plus");
    }
    if (modDisk > 0) AddItemC(menu, target, paths, "Move to Folder…", "moveTo", "folder.badge.gearshape");
    AddItemObj(menu, target, paths, [NSString stringWithFormat:@"Share %lu Items", (unsigned long)n], "share", "square.and.arrow.up");

    if (modDisk > 0 || phDel > 0) {
        AddSeparator(menu);
        NSString *delTitle = (phDel > 0 && modDisk == 0)
            ? [NSString stringWithFormat:@"Delete %lu Items from Photos", (unsigned long)phDel]
            : [NSString stringWithFormat:@"Move %lu Items to Trash", (unsigned long)(modDisk + phDel)];
        AddItemObj(menu, target, paths, delTitle, "trash", "trash");
    }
    return menu;
}

NSMenu *LPContextMenu(NSString *path) {
    if (!path.length) return nil;
    LPHost *target = host;
    if (target.selectedIndices.count > 1) {
        NSArray<NSString *> *sel = [target selectedPaths];
        if (sel.count > 1 && [sel containsObject:path]) return LPContextMenuForPaths(sel);
    }
    BOOL isPhotos = LPIsPhotoURI(path);
    BOOL isVideo = LPIsVideoPath(path);
    BOOL isAudio = LPIsAudioPath(path);
    BOOL isMedia = isVideo || isAudio;
    BOOL isSVG = LPIsSVGPath(path);
    if (!isPhotos && !LPCanReadDiskFile(path)) return nil;
    NSMenu *menu = [NSMenu new];
    AddItemC(menu, target, path, "Copy", "copy", "doc.on.doc");
    if (!isPhotos) AddItemC(menu, target, path, "Copy Path", "copyPath", "link");
    if (!isMedia) {
        AddItemC(menu, target, path, "Copy Text (OCR)", "ocr", "text.viewfinder");
        AddItemC(menu, target, path, "Select Text (Live Text)", "liveText", "character.cursor.ibeam");
        AddItemC(menu, target, path, "Copy Subject (No Background)", "copySubject", "person.crop.rectangle");
        AddItemC(menu, target, path, "Pick Color…", "pickColor", "eyedropper");
    } else if (isVideo) {
        AddItemC(menu, target, path, "Select Text on Frame", "liveText", "text.viewfinder");
        AddItemC(menu, target, path, "Pick Color…", "pickColor", "eyedropper");
    }

    if (isPhotos) {
        if (LPPhotoCanFavorite(path)) {
            BOOL fav = LPPhotoIsFavorite(path);
            AddItemC(menu, target, path, fav ? "Unfavorite" : "Favorite", "favorite", fav ? "heart.slash" : "heart");
        }
        if (!isMedia) {
            AddSeparator(menu);
            if (LPCanCropPath(path)) AddItemC(menu, target, path, "Crop…", "crop", "crop");
            AddItemC(menu, target, path, "Convert / Resize…", "convert", "arrow.triangle.2.circlepath");
            AddItemC(menu, target, path, "Compress to Size…", "compress", "doc.zipper");
        } else if (isVideo) {
            AddSeparator(menu);
            AddItemC(menu, target, path, "Compress to Size…", "compress", "doc.zipper");
        }
        if (LPPhotoCanDelete(path)) {
            AddSeparator(menu);
            AddItemC(menu, target, path, "Delete from Photos", "trash", "trash");
        }
        return menu;
    }

    AddSeparator(menu);
    AddItemC(menu, target, path, "Open in New Window", "openInNewWindow", "macwindow.badge.plus");
    AddItemC(menu, target, path, "Show in Finder", "reveal", "folder");
    NSURL *url = [NSURL fileURLWithPath:path];
    NSMenu *apps = [NSMenu new];
    for (NSURL *app in [NSWorkspace.sharedWorkspace URLsForApplicationsToOpenURL:url]) {
        if ([app isEqual:NSBundle.mainBundle.bundleURL]) continue;
        NSMenuItem *item = Command(app.lastPathComponent.stringByDeletingPathExtension, LPS("openWith"), @"", target);
        item.representedObject = @[url, app];
        item.image = [NSWorkspace.sharedWorkspace iconForFile:app.path];
        item.image.size = NSMakeSize(16, 16);
        [apps addItem:item];
    }
    if (apps.numberOfItems > 0) {
        NSMenuItem *open = [menu addItemWithTitle:LPS("Open With") action:NULL keyEquivalent:@""];
        open.image = LPSymbol(LPS("arrow.up.forward.app"));
        open.submenu = apps;
    }

    BOOL canRotate = LPCanRotatePath(path);
    BOOL canCrop = LPCanCropPath(path);
    BOOL canStrip = LPCanStripPath(path);
    BOOL canModify = LPCanModifyDiskFile(path);

    AddSeparator(menu);
    if (canRotate) {
        AddItemC(menu, target, path, "Rotate Left", "left", "rotate.left");
        AddItemC(menu, target, path, "Rotate Right", "right", "rotate.right");
        AddItemC(menu, target, path, "Flip Horizontal", "flipH", "arrow.left.and.right.righttriangle.left.righttriangle.right");
        AddItemC(menu, target, path, "Flip Vertical", "flipV", "arrow.up.and.down.righttriangle.up.righttriangle.down");
    }
    if (canCrop) AddItemC(menu, target, path, "Crop…", "crop", "crop");
    if (!isAudio && (!isVideo || !LPIsDemuxedPath(path)))
        AddItemC(menu, target, path, isVideo ? "Export Video…" : "Convert / Resize…", "convert", "arrow.triangle.2.circlepath");
    if (!isAudio)
        AddItemC(menu, target, path, "Compress to Size…", "compress", "doc.zipper");
    if (isVideo && LPIsDemuxedPath(path))
        AddItemC(menu, target, path, "Remux to MP4 (Lossless)", "remuxMP4", "film.stack");
    if (canStrip) AddItemC(menu, target, path, "Strip EXIF & GPS", "stripMeta", "location.slash");
    if (isMedia) {
        LPVideoHostView *vh = target.pane.canvas.videoHost;
        if (vh && vh.playingVideo) {
            NSMenu *spdMenu = [NSMenu new];
            static const float kSpeeds[6] = {0.5f, 0.75f, 1.0f, 1.25f, 1.5f, 2.0f};
            static const char *const kSpeedLabels[6] = {"0.5×", "0.75×", "1× (Normal)", "1.25×", "1.5×", "2×"};
            float curSpd = [vh currentSpeed];
            for (int si = 0; si < 6; si++) {
                NSMenuItem *sit = Command(LPS(kSpeedLabels[si]), LPS("setSpeed"), LPS(""), target);
                sit.representedObject = @(kSpeeds[si]);
                sit.state = (fabsf(curSpd - kSpeeds[si]) < 0.02f) ? NSControlStateValueOn : NSControlStateValueOff;
                [spdMenu addItem:sit];
            }
            NSMenuItem *spdItem = [menu addItemWithTitle:LPS("Playback Speed") action:NULL keyEquivalent:LPS("")];
            spdItem.image = LPSymbol(LPS("gauge.with.needle"));
            spdItem.submenu = spdMenu;

            NSMenuItem *loopIt = Command(LPS("Loop Playback"), LPS("toggleLoop"), LPS(""), target);
            loopIt.image = LPSymbol(LPS("repeat"));
            loopIt.state = [vh isLooping] ? NSControlStateValueOn : NSControlStateValueOff;
            [menu addItem:loopIt];

            if (isVideo) AddItemC(menu, target, path, "Picture in Picture", "togglePiP", "pip.enter");
        }
        AddItemC(menu, target, path, "AirPlay / Cast…", "airplayCast", "airplayvideo");
        AddItemC(menu, target, path, "Cast to Chromecast / Google TV…", "castChromecast", "tv");
        if (vh && vh.playingVideo && !isAudio && [vh hasActiveHlsOrAirPlay]) {
            AddItemC(menu, target, path, "Reconnect AirPlay", "resetAirPlay", "arrow.clockwise");
        }
        AddSeparator(menu);
    }
    if (isVideo) {
        AddItemC(menu, target, path, "Save Video Frame…", "grabFrame", "camera.aperture");
        AddItemC(menu, target, path, "Trim Video…", "trimVideo", "scissors");
    }

    AddSeparator(menu);
    if (canModify) AddItemC(menu, target, path, "Rename…", "rename", "pencil");
    AddItemC(menu, target, path, "Copy to Folder…", "copyTo", "folder.badge.plus");
    if (canModify) AddItemC(menu, target, path, "Move to Folder…", "moveTo", "folder.badge.gearshape");
    if (!isMedia) {
        AddItemC(menu, target, path, "AirPlay Photo to TV…", "airplayCast", "airplayvideo");
        AddItemC(menu, target, path, "Cast Photo to Chromecast / Google TV…", "castChromecast", "tv");
    }
    if (!isMedia && !isSVG) AddItemC(menu, target, path, "Set as Wallpaper", "wallpaper", "desktopcomputer");

    if (canModify) {
        AddSeparator(menu);
        AddItemC(menu, target, path, "Move to Trash", "trash", "trash");
    }
    return menu;
}

static void PromptRename(LPHost *target, NSString *path) {
    NSString *oldName = path.lastPathComponent;
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"Rename Photo";
    alert.informativeText = @"Enter a new file name:";
    [alert addButtonWithTitle:@"Rename"];
    [alert addButtonWithTitle:@"Cancel"];
    NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 290, 24)];
    input.stringValue = oldName;
    alert.accessoryView = input;
    [alert beginSheetModalForWindow:target.window completionHandler:^(NSModalResponse resp) {
        if (resp != NSAlertFirstButtonReturn) return;
        NSString *nextName = [input.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!nextName.length || [nextName isEqual:oldName] || [nextName containsString:@"/"]) return;
        NSString *newPath = [path.stringByDeletingLastPathComponent stringByAppendingPathComponent:nextName];
        if ([NSFileManager.defaultManager fileExistsAtPath:newPath]) {
            LPToastCOnHost(target, "A file with that name already exists");
            return;
        }
        if ([NSFileManager.defaultManager moveItemAtPath:path toPath:newPath error:nil]) {
            [target dispatchData:@"renamed" data:LPEncodePaths(@[path, newPath]) number:0];
            LPToastOnHost(target, [@"Renamed to " stringByAppendingString:nextName]);
        } else {
            LPToastCOnHost(target, "Couldn’t rename file");
        }
    }];
    // Pre-select filename stem (leaving extension intact) for fast typing.
    [target.window makeFirstResponder:input];
    NSText *editor = input.currentEditor;
    NSUInteger stemLen = oldName.stringByDeletingPathExtension.length;
    if (editor && stemLen > 0) editor.selectedRange = NSMakeRange(0, stemLen);
}

static void PrintPhoto(LPHost *target, NSString *path) {
    NSImage *img = [target.images cached:path full:YES].image ?: target.pane.canvas.photo.image;
    if (!img) return;
    NSPrintInfo *info = [NSPrintInfo.sharedPrintInfo copy];
    info.horizontallyCentered = YES;
    info.verticallyCentered = YES;
    NSRect page = info.imageablePageBounds;
    NSSize isz = img.size;
    if (isz.width <= 0 || isz.height <= 0) return;
    CGFloat scale = MIN(page.size.width / isz.width, page.size.height / isz.height);
    NSImageView *view = [[NSImageView alloc] initWithFrame:NSMakeRect(0, 0, isz.width * scale, isz.height * scale)];
    view.image = img;
    view.imageScaling = NSImageScaleProportionallyUpOrDown;
    NSPrintOperation *op = [NSPrintOperation printOperationWithView:view printInfo:info];
    [op runOperationModalForWindow:target.window delegate:nil didRunSelector:NULL contextInfo:NULL];
}

static __attribute__((noinline)) BOOL SliceEq(const uint8_t *b, size_t n, const char *s) {
    return strlen(s) == n && memcmp(b, s, n) == 0;
}

void redroom_action(TEXT(action), TEXT(file)) {
    LPHost *target = host;
    NSArray<NSString *> *paths = LPDecodePaths(file, fileLength);
    NSString *path = paths.firstObject ?: @"";
    BOOL isPhotos = LPIsPhotoURI(path);
    NSURL *url = (path.length && !isPhotos) ? [NSURL fileURLWithPath:path] : nil;
    LPVideoHostView *vh = target.pane.canvas.videoHost;
#define CMD(s) SliceEq(action, actionLength, s)

    if (CMD("clearRecentMenu")) [appDelegate.menus[@"recent"] removeAllItems];
    else if (CMD("selectAll")) [target selectAllPhotos];
    else if (CMD("newWindow")) {
        uint64_t h = redroom_new_viewer();
        if (h) [appDelegate spawnWindowWithHandle:h ownsHandle:YES cascade:YES];
    } else if (CMD("openInNewWindow")) {
        NSUInteger lim = MIN((NSUInteger)4, paths.count);
        for (NSUInteger i = 0; i < lim; i++) {
            NSString *p = paths[i];
            if (!p.length) continue;
            uint64_t h = redroom_new_viewer();
            if (!h) continue;
            LPHost *w = [appDelegate spawnWindowWithHandle:h ownsHandle:YES cascade:YES];
            if (LPIsPhotoURI(p)) [w dispatch:@"photos" value:p number:0];
            else [w openURLs:@[[NSURL fileURLWithPath:p]]];
        }
    } else if (CMD("openPanel")) {
        NSOpenPanel *panel = NSOpenPanel.openPanel;
        panel.canChooseFiles = panel.canChooseDirectories = panel.allowsMultipleSelection = YES;
        NSMutableArray<UTType *> *types = [@[UTTypeImage, UTTypeMovie, UTTypeAudio] mutableCopy];
        static const char *const exts[] = {"mkv", "webm", "ts", "m2ts", "avi", "flv", "ogg", "opus", "oga", "flac"};
        for (size_t i = 0; i < sizeof(exts) / sizeof(exts[0]); i++) {
            UTType *t = [UTType typeWithFilenameExtension:LPS(exts[i])];
            if (t) [types addObject:t];
        }
        panel.allowedContentTypes = types;
        [panel beginSheetModalForWindow:target.window completionHandler:^(NSModalResponse response) {
            if (response == NSModalResponseOK) [target openURLs:panel.URLs];
        }];
    } else if (CMD("openURL")) {
        LPPresentOpenURLSheet(target);
    } else if (CMD("setDefaultViewer")) {
        LPPresentDefaultViewerPrompt(target, NO);
    } else if (CMD("installQuickActions")) {
        LPInstallFinderQuickActions(target);
    } else if (CMD("checkUpdates")) {
        LPCheckForUpdates(target, YES);
    } else if (CMD("autoCheckUpdates")) {
        LPToggleAutoCheckUpdates(target);
    } else if (CMD("autoSidebar")) {
        BOOL show = [path isEqual:@"1"];
        target.openedSingleFile = !show;
        if (!target.pane.gridVisible) {
            target.sidebar.collapsed = show
                ? [NSUserDefaults.standardUserDefaults boolForKey:@"sidebarCollapsed"]
                : YES;
        }
    } else if (CMD("floatTop")) {
        BOOL next = (target.window.level != NSFloatingWindowLevel);
        target.window.level = next ? NSFloatingWindowLevel : NSNormalWindowLevel;
        appDelegate.commands[@"floatTop"].state = next;
        LPToastC(next ? "Window floating on top" : "Float on top off");
    } else if (CMD("autoPlayNext")) {
        BOOL next = ![NSUserDefaults.standardUserDefaults boolForKey:@"autoPlayNext"];
        [NSUserDefaults.standardUserDefaults setBool:next forKey:@"autoPlayNext"];
        appDelegate.commands[@"autoPlayNext"].state = next;
        LPToastC(next ? "Auto-play next on" : "Auto-play next off");
    } else if (CMD("multiPlayer")) {
        BOOL next = ![NSUserDefaults.standardUserDefaults boolForKey:@"multiVideoPlayer"];
        [NSUserDefaults.standardUserDefaults setBool:next forKey:@"multiVideoPlayer"];
        appDelegate.commands[@"multiPlayer"].state = next;
        LPToastC(next ? "Multiple video players enabled" : "Single video player mode");
    } else if (CMD("onlineSubtitles")) {
        BOOL next = ![NSUserDefaults.standardUserDefaults boolForKey:LPS("onlineSubtitlesEnabled")];
        [NSUserDefaults.standardUserDefaults setBool:next forKey:LPS("onlineSubtitlesEnabled")];
        appDelegate.commands[LPS("onlineSubtitles")].state = next;
        LPToastC(next ? "Auto-fetch online subtitles enabled" : "Auto-fetch online subtitles off");
        if (vh.playingVideo) [vh onOnlineSubtitlesToggled:next];
    } else if (CMD("searchSubtitles")) [vh presentOnlineSubtitleSearch];
    else if (CMD("airplayCast")) {
        if (vh.isChromecastCasting) {
            [vh presentChromecastPickerFromView:target.buttons[LPS("airplayCast")] ?: target.pane];
        } else if (vh.playingVideo) {
            [vh triggerAirPlayOrRemux];
        } else if (target.pane.canvas.photo.image) {
            if (!target.pane.canvas.videoHost) {
                LPVideoHostView *v = [[LPVideoHostView alloc] initWithFrame:target.pane.canvas.bounds];
                v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
                v.hidden = YES;
                [target.pane.canvas addSubview:v];
                target.pane.canvas.videoHost = v;
            }
            if (!target.pane.canvas.videoHost.hasAirPlayRoutes && [[LPCastManager shared] hasDevices]) {
                [target.pane.canvas.videoHost presentChromecastPickerFromView:target.buttons[LPS("airplayCast")] ?: target.pane];
            } else {
                [target.pane.canvas.videoHost castPhotoImage:target.pane.canvas.photo.image path:target.current openPicker:YES];
            }
        }
    }
    else if (CMD("castChromecast")) {
        if (!target.pane.canvas.videoHost) {
            LPVideoHostView *v = [[LPVideoHostView alloc] initWithFrame:target.pane.canvas.bounds];
            v.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
            v.hidden = YES;
            [target.pane.canvas addSubview:v];
            target.pane.canvas.videoHost = v;
        }
        NSView *anchor = target.buttons[LPS("airplayCast")] ?: target.pane;
        [target.pane.canvas.videoHost presentChromecastPickerFromView:anchor];
    }
    else if (CMD("pickColor")) LPPickScreenColor(target);
    else if (CMD("liveText")) [target.pane.canvas toggleLiveTextHighlight];
    else if (CMD("shortcuts")) [target.pane toggleShortcutSheet];
    else if (CMD("resetAirPlay")) [vh resetAirPlayConnection:nil];
    else if (CMD("toggleLoop")) [vh toggleLoop:nil];
    else if (CMD("togglePiP")) [vh togglePictureInPicture];
    else if (CMD("abLoop")) [vh cycleABLoop];
    else if (CMD("videoAspect")) [vh cycleAspectRatio];
    else if (CMD("videoRotate")) [vh rotatePreview90];
    else if (CMD("fitVideoWindow")) [vh fitWindowToVideo];
    else if (CMD("prevChapter")) [vh jumpChapter:-1];
    else if (CMD("nextChapter")) [vh jumpChapter:1];
    else if (CMD("subDelayMinus")) [vh adjustSubtitleDelay:-0.25];
    else if (CMD("subDelayPlus")) [vh adjustSubtitleDelay:0.25];
    else if (CMD("subSize")) [vh cycleSubtitleSize];
    else if (CMD("remuxMP4")) LPRemuxToMP4(target, path);
    else if (CMD("sidebar")) {
        [target.split toggleSidebar:nil];
        if (!target.openedSingleFile) {
            [NSUserDefaults.standardUserDefaults setBool:target.sidebar.collapsed forKey:@"sidebarCollapsed"];
        }
    } else if (CMD("grid")) {
        BOOL on = [path isEqual:@"1"];
        [target.pane endCrop];
        [target.pane endCompare];
        if (on) {
            target.sidebarWasCollapsedBeforeGrid = target.sidebar.collapsed;
            target.sidebar.collapsed = YES;
        } else {
            target.sidebar.collapsed = target.sidebarWasCollapsedBeforeGrid;
        }
        [target.pane setGridMode:on];
    } else if (CMD("search")) {
        [target.pane setSearchMode:!target.pane.searchVisible];
    } else if (CMD("clearFilter")) {
        target.pane.searchField.stringValue = @"";
        target.pane.searchCount.stringValue = @"";
        if (target.pane.searchVisible) [target.pane setSearchMode:NO];
    } else if (CMD("filterCount")) {
        target.pane.searchCount.stringValue = path;
        target.pane.needsLayout = YES;
    } else if (CMD("bg")) {
        [target.pane applyBackground:path];
    } else if (CMD("hud")) {
        target.pane.hudVisible = [path isEqual:@"1"];
        [target.pane setHudText:target.pane.hud.stringValue];
    } else if (CMD("lockZoom")) {
        target.pane.canvas.zoomLocked = [path isEqual:@"1"];
    } else if (CMD("fullscreen") ||
             (CMD("exitFullscreen") && (target.window.styleMask & NSWindowStyleMaskFullScreen)))
        [target.window toggleFullScreen:nil];
    else if (CMD("reveal") && url) [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[url]];
    else if (CMD("copyPath")) {
        NSMutableArray<NSString *> *diskPaths = [NSMutableArray array];
        for (NSString *p in paths) if (!LPIsPhotoURI(p)) [diskPaths addObject:p];
        if (!diskPaths.count) return;
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        [pb clearContents];
        [pb setString:[diskPaths componentsJoinedByString:@"\n"] forType:NSPasteboardTypeString];
        LPToast(diskPaths.count == 1 ? LPS("Copied path") : [NSString stringWithFormat:@"Copied %lu paths", (unsigned long)diskPaths.count]);
    } else if (CMD("ocr")) LPOcrImage(target, path);
    else if (CMD("copySubject")) LPCopySubject(target, path);
    else if (CMD("stripMeta")) LPStripMetadataPaths(target, paths);
    else if (CMD("crop")) {
        if (!target.pane.gridVisible && LPCanCropPath(path)) [target.pane beginCrop:path];
    } else if (CMD("compare")) {
        [target.pane beginCompare:paths.count > 1 ? paths : [target selectedPaths]];
    } else if (CMD("convert")) LPPresentConvertSheet(target, paths);
    else if (CMD("compress")) LPPresentCompressSheet(target, paths);
    else if (CMD("wallpaper")) LPSetWallpaper(target, path);
    else if (CMD("grabFrame")) LPGrabVideoFrame(target, path);
    else if (CMD("trimVideo")) {
        if (!vh.playingVideo && path.length && LPIsVideoPath(path)) {
            [target.pane setGridMode:NO];
            [target.pane.canvas showVideo:path];
        }
        if (vh.playingVideo && !vh.isAudioOnly) [vh toggleTrimMode];
    } else if (CMD("copy")) {
        if (isPhotos) { LPPhotoCopy(path); return; }
        NSMutableArray<NSURL *> *urls = [NSMutableArray array];
        for (NSString *p in paths) if (!LPIsPhotoURI(p)) [urls addObject:[NSURL fileURLWithPath:p]];
        if (!urls.count) return;
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        [pb clearContents];
        [pb writeObjects:urls];
        if (urls.count == 1) {
            NSData *tiff = [target.images cached:path full:YES].image.TIFFRepresentation;
            if (tiff) [pb setData:tiff forType:NSPasteboardTypeTIFF];
        }
        LPToastC("Copied");
    } else if (CMD("share")) {
        NSButton *button = target.buttons[@"share"];
        if (isPhotos) {
            if (paths.count > 1) LPPhotoShareMany(paths, button);
            else LPPhotoShare(path, button);
            return;
        }
        NSMutableArray<NSURL *> *urls = [NSMutableArray array];
        for (NSString *p in paths) if (!LPIsPhotoURI(p)) [urls addObject:[NSURL fileURLWithPath:p]];
        if (!urls.count) return;
        NSSharingServicePicker *picker = [[NSSharingServicePicker alloc] initWithItems:urls];
        [picker showRelativeToRect:button.bounds ofView:button preferredEdge:NSRectEdgeMinY];
    } else if (CMD("deletePhoto") && isPhotos) LPPhotoDelete(path);
    else if (CMD("deletePhotos") && paths.count) LPPhotoDeleteMany(paths);
    else if (CMD("favorite") && isPhotos) {
        if (paths.count > 1) LPPhotoToggleFavoriteMany(paths);
        else LPPhotoToggleFavorite(path);
    } else if (CMD("rename") && !isPhotos) {
        if (paths.count > 1) LPPresentBatchRenameSheet(target, paths);
        else PromptRename(target, path);
    } else if (CMD("copyTo")) LPTransferPathsToFolder(target, paths, NO);
    else if (CMD("moveTo")) LPTransferPathsToFolder(target, paths, YES);
    else if (CMD("print")) PrintPhoto(target, path);
    else {
        NSString *command = STRING(action);
        if ([command hasPrefix:@"zoom"] || CMD("fit") || command.integerValue > 0) {
            if (target.pane.compareVisible) {
                [target.pane.compareView adjustZoom:command];
                return;
            }
            if (target.pane.gridVisible) {
                if (CMD("zoomIn")) [target.pane.grid scaleTiles:1.18];
                else if (CMD("zoomOut")) [target.pane.grid scaleTiles:1.0 / 1.18];
                else if (CMD("fit")) { target.pane.grid.itemSize = 168; [target.pane.grid scaleTiles:1.0]; }
                return;
            }
            if (vh.playingVideo && !vh.isAudioOnly) {
                [vh adjustZoom:command.integerValue ? @"percent" : command amount:command.integerValue];
                return;
            }
            [target.pane.canvas adjust:command.integerValue ? @"percent" : command amount:command.integerValue event:nil];
            if (CMD("fit")) LPToastC("Fit");
        }
    }
#undef CMD
}
