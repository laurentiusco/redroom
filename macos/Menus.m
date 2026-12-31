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
        if ([identifier isEqual:@"photos"]) sub.delegate = appDelegate;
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
    toolbar.delegate = self;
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

    BOOL showGrid     = hasPhoto;
    BOOL showZoom     = hasPhoto && (!isMedia || grid);
    BOOL showPiP      = isVideo && !isAudio && !grid;
    BOOL showAirPlay  = isMedia && !grid;
    BOOL showCompress = hasPhoto && !isAudio && !isStream && !grid;
    BOOL showPlay     = hasPhoto && !isMedia && !grid && count > 1;
    BOOL showShare    = hasPhoto && !isStream;
    BOOL showInfo     = hasPhoto && !isStream;

    NSDictionary<NSString *, NSNumber *> *vis = @{
        @"grid": @(showGrid),
        @"zoomOut": @(showZoom),
        @"zoom": @(showZoom),
        @"zoomIn": @(showZoom),
        @"togglePiP": @(showPiP),
        @"airplayCast": @(showAirPlay),
        @"compress": @(showCompress),
        @"play": @(showPlay),
        @"share": @(showShare),
        @"info": @(showInfo),
    };
    for (NSString *key in vis) {
        BOOL show = vis[key].boolValue;
        NSToolbarItem *item = target.toolbarItems[key];
        if (@available(macOS 15.0, *)) {
            if (item && item.hidden != !show) item.hidden = !show;
        }
        NSButton *btn = target.buttons[key];
        if (btn) btn.enabled = show;
    }
    NSButton *airBtn = target.buttons[@"airplayCast"];
    if (airBtn) {
        airBtn.image = LPSymbol(isAudio ? @"airplayaudio" : @"airplayvideo");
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

    NSUInteger count = host.table.photoCount;
    host.buttons[@"grid"].image = LPSymbol(grid ? @"rectangle" : @"square.grid.2x2");
    host.buttons[@"grid"].toolTip = grid ? @"Single Photo View (G)" : @"Grid View (G)";
    host.pane.playing = playing;
    NSButton *playBtn = host.buttons[@"play"];
    playBtn.image = LPSymbol(playing ? @"pause.fill" : @"play.fill");
    playBtn.toolTip = playing ? @"Pause Slideshow" : @"Play Slideshow";
    [playBtn setAccessibilityLabel:playBtn.toolTip];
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

static void AddItemObj(NSMenu *menu, LPHost *target, id obj, NSString *title, NSString *name, NSString *symbol) {
    NSMenuItem *item = Command(title, name, @"", target);
    item.image = LPSymbol(symbol);
    item.representedObject = obj;
    [menu addItem:item];
}

static void AddItem(NSMenu *menu, LPHost *target, NSString *path, NSString *title, NSString *name, NSString *symbol) {
    AddItemObj(menu, target, path, title, name, symbol);
}

static void AddSeparator(NSMenu *menu) {
    if (menu.numberOfItems > 0 && !menu.itemArray.lastObject.isSeparatorItem)
        [menu addItem:NSMenuItem.separatorItem];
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

    if (imgs >= 2 && imgs <= 4)
        AddItemObj(menu, target, paths, @"Compare Side by Side", @"compare", @"rectangle.split.2x1");
    if (imgs > 0)
        AddItemObj(menu, target, paths, [NSString stringWithFormat:@"Convert / Resize %lu Images…", (unsigned long)imgs],
                   @"convert", @"arrow.triangle.2.circlepath");
    if (imgs + vids > 0)
        AddItemObj(menu, target, paths, [NSString stringWithFormat:@"Compress %lu Items to Size…", (unsigned long)(imgs + vids)],
                   @"compress", @"arrow.down.right.and.arrow.up.left");
    if (rot > 0) {
        AddSeparator(menu);
        AddItemObj(menu, target, paths, @"Rotate Left", @"left", @"rotate.left");
        AddItemObj(menu, target, paths, @"Rotate Right", @"right", @"rotate.right");
        AddItemObj(menu, target, paths, @"Flip Horizontal", @"flipH", @"arrow.left.and.right.righttriangle.left.righttriangle.right");
        AddItemObj(menu, target, paths, @"Flip Vertical", @"flipV", @"arrow.up.and.down.righttriangle.up.righttriangle.down");
    }
    if (strip > 0) AddItemObj(menu, target, paths, @"Strip EXIF & GPS", @"stripMeta", @"location.slash");
    if (phFav > 0) AddItemObj(menu, target, paths, @"Toggle Favorite", @"favorite", @"heart");

    AddSeparator(menu);
    if (modDisk >= 2)
        AddItemObj(menu, target, paths, [NSString stringWithFormat:@"Batch Rename %lu Files…", (unsigned long)modDisk], @"rename", @"pencil");
    if (readDisk > 0) {
        AddItemObj(menu, target, paths, @"Copy Paths", @"copyPath", @"doc.on.clipboard");
        AddItemObj(menu, target, paths, @"Copy to Folder…", @"copyTo", @"folder.badge.plus");
    }
    if (modDisk > 0) AddItemObj(menu, target, paths, @"Move to Folder…", @"moveTo", @"folder.badge.gearshape");
    AddItemObj(menu, target, paths, [NSString stringWithFormat:@"Share %lu Items", (unsigned long)n], @"share", @"square.and.arrow.up");

    if (modDisk > 0 || phDel > 0) {
        AddSeparator(menu);
        NSString *delTitle = (phDel > 0 && modDisk == 0)
            ? [NSString stringWithFormat:@"Delete %lu Items from Photos", (unsigned long)phDel]
            : [NSString stringWithFormat:@"Move %lu Items to Trash", (unsigned long)(modDisk + phDel)];
        AddItemObj(menu, target, paths, delTitle, @"trash", @"trash");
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
    AddItem(menu, target, path, @"Copy", @"copy", @"doc.on.doc");
    if (!isPhotos) AddItem(menu, target, path, @"Copy Path", @"copyPath", @"link");
    if (!isMedia) {
        AddItem(menu, target, path, @"Copy Text (OCR)", @"ocr", @"text.viewfinder");
        AddItem(menu, target, path, @"Copy Subject (No Background)", @"copySubject", @"person.crop.rectangle");
    }

    if (isPhotos) {
        if (LPPhotoCanFavorite(path)) {
            BOOL fav = LPPhotoIsFavorite(path);
            AddItem(menu, target, path, fav ? @"Unfavorite" : @"Favorite", @"favorite", fav ? @"heart.slash" : @"heart");
        }
        if (!isMedia) {
            AddSeparator(menu);
            if (LPCanCropPath(path)) AddItem(menu, target, path, @"Crop…", @"crop", @"crop");
            AddItem(menu, target, path, @"Convert / Resize…", @"convert", @"arrow.triangle.2.circlepath");
            AddItem(menu, target, path, @"Compress to Size…", @"compress", @"arrow.down.right.and.arrow.up.left");
        } else if (isVideo) {
            AddSeparator(menu);
            AddItem(menu, target, path, @"Compress to Size…", @"compress", @"arrow.down.right.and.arrow.up.left");
        }
        if (LPPhotoCanDelete(path)) {
            AddSeparator(menu);
            AddItem(menu, target, path, @"Delete from Photos", @"trash", @"trash");
        }
        return menu;
    }

    AddSeparator(menu);
    AddItem(menu, target, path, @"Show in Finder", @"reveal", @"folder");
    NSURL *url = [NSURL fileURLWithPath:path];
    NSMenu *apps = [NSMenu new];
    for (NSURL *app in [NSWorkspace.sharedWorkspace URLsForApplicationsToOpenURL:url]) {
        if ([app isEqual:NSBundle.mainBundle.bundleURL]) continue;
        NSMenuItem *item = Command(app.lastPathComponent.stringByDeletingPathExtension, @"openWith", @"", target);
        item.representedObject = @[url, app];
        item.image = [NSWorkspace.sharedWorkspace iconForFile:app.path];
        item.image.size = NSMakeSize(16, 16);
        [apps addItem:item];
    }
    if (apps.numberOfItems > 0) {
        NSMenuItem *open = [menu addItemWithTitle:@"Open With" action:NULL keyEquivalent:@""];
        open.image = LPSymbol(@"arrow.up.forward.app");
        open.submenu = apps;
    }

    BOOL canRotate = LPCanRotatePath(path);
    BOOL canCrop = LPCanCropPath(path);
    BOOL canStrip = LPCanStripPath(path);
    BOOL canModify = LPCanModifyDiskFile(path);

    AddSeparator(menu);
    if (canRotate) {
        AddItem(menu, target, path, @"Rotate Left", @"left", @"rotate.left");
        AddItem(menu, target, path, @"Rotate Right", @"right", @"rotate.right");
        AddItem(menu, target, path, @"Flip Horizontal", @"flipH", @"arrow.left.and.right.righttriangle.left.righttriangle.right");
        AddItem(menu, target, path, @"Flip Vertical", @"flipV", @"arrow.up.and.down.righttriangle.up.righttriangle.down");
    }
    if (canCrop) AddItem(menu, target, path, @"Crop…", @"crop", @"crop");
    if (!isAudio && (!isVideo || !LPIsDemuxedPath(path)))
        AddItem(menu, target, path, isVideo ? @"Export Video…" : @"Convert / Resize…", @"convert", @"arrow.triangle.2.circlepath");
    if (!isAudio)
        AddItem(menu, target, path, @"Compress to Size…", @"compress", @"arrow.down.right.and.arrow.up.left");
    if (isVideo && LPIsDemuxedPath(path))
        AddItem(menu, target, path, @"Remux to MP4 (Lossless)", @"remuxMP4", @"film.stack");
    if (canStrip) AddItem(menu, target, path, @"Strip EXIF & GPS", @"stripMeta", @"location.slash");
    if (isVideo) {
        AddItem(menu, target, path, @"Save Video Frame…", @"grabFrame", @"camera.aperture");
        AddItem(menu, target, path, @"Trim Video…", @"trimVideo", @"scissors");
    }
    if (isMedia) {
        AddItem(menu, target, path, @"AirPlay / Cast…", @"airplayCast", @"airplayvideo");
    }

    AddSeparator(menu);
    if (canModify) AddItem(menu, target, path, @"Rename…", @"rename", @"pencil");
    AddItem(menu, target, path, @"Copy to Folder…", @"copyTo", @"folder.badge.plus");
    if (canModify) AddItem(menu, target, path, @"Move to Folder…", @"moveTo", @"folder.badge.gearshape");
    if (!isMedia && !isSVG) AddItem(menu, target, path, @"Set as Wallpaper", @"wallpaper", @"desktopcomputer");

    if (canModify) {
        AddSeparator(menu);
        AddItem(menu, target, path, @"Move to Trash", @"trash", @"trash");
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
            LPRunOnHost(target, ^BOOL { LPToast(@"A file with that name already exists"); return YES; });
            return;
        }
        if ([NSFileManager.defaultManager moveItemAtPath:path toPath:newPath error:nil]) {
            [target dispatchData:@"renamed" data:LPEncodePaths(@[path, newPath]) number:0];
            LPRunOnHost(target, ^BOOL { LPToast([@"Renamed to " stringByAppendingString:nextName]); return YES; });
        } else {
            LPRunOnHost(target, ^BOOL { LPToast(@"Couldn’t rename file"); return YES; });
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

void redroom_action(TEXT(action), TEXT(file)) {
    LPHost *target = host;
    NSString *command = STRING(action);
    NSArray<NSString *> *paths = LPDecodePaths(file, fileLength);
    NSString *path = paths.firstObject ?: @"";
    BOOL isPhotos = LPIsPhotoURI(path);
    NSURL *url = (path.length && !isPhotos) ? [NSURL fileURLWithPath:path] : nil;

    if ([command isEqual:@"clearRecentMenu"]) [appDelegate.menus[@"recent"] removeAllItems];
    else if ([command isEqual:@"selectAll"]) [target selectAllPhotos];
    else if ([command isEqual:@"newWindow"]) {
        uint64_t h = redroom_new_viewer();
        if (h) [appDelegate spawnWindowWithHandle:h ownsHandle:YES cascade:YES];
    } else if ([command isEqual:@"openPanel"]) {
        NSOpenPanel *panel = NSOpenPanel.openPanel;
        panel.canChooseFiles = panel.canChooseDirectories = panel.allowsMultipleSelection = YES;
        NSMutableArray<UTType *> *types = [@[UTTypeImage, UTTypeMovie, UTTypeAudio] mutableCopy];
        for (NSString *ext in @[@"mkv", @"webm", @"ts", @"m2ts", @"avi", @"flv", @"ogg", @"opus", @"oga", @"flac"]) {
            UTType *t = [UTType typeWithFilenameExtension:ext];
            if (t) [types addObject:t];
        }
        panel.allowedContentTypes = types;
        [panel beginSheetModalForWindow:target.window completionHandler:^(NSModalResponse response) {
            if (response == NSModalResponseOK) [target openURLs:panel.URLs];
        }];
    } else if ([command isEqual:@"openURL"]) {
        LPPresentOpenURLSheet(target);
    } else if ([command isEqual:@"setDefaultViewer"]) {
        LPPresentDefaultViewerPrompt(target, NO);
    } else if ([command isEqual:@"autoSidebar"]) {
        BOOL show = [path isEqual:@"1"];
        target.openedSingleFile = !show;
        if (!target.pane.gridVisible) {
            target.sidebar.collapsed = show
                ? [NSUserDefaults.standardUserDefaults boolForKey:@"sidebarCollapsed"]
                : YES;
        }
    } else if ([command isEqual:@"floatTop"]) {
        BOOL next = (target.window.level != NSFloatingWindowLevel);
        target.window.level = next ? NSFloatingWindowLevel : NSNormalWindowLevel;
        appDelegate.commands[@"floatTop"].state = next;
        LPToast(next ? @"Window floating on top" : @"Float on top off");
    } else if ([command isEqual:@"autoPlayNext"]) {
        BOOL next = ![NSUserDefaults.standardUserDefaults boolForKey:@"autoPlayNext"];
        [NSUserDefaults.standardUserDefaults setBool:next forKey:@"autoPlayNext"];
        appDelegate.commands[@"autoPlayNext"].state = next;
        LPToast(next ? @"Auto-play next on" : @"Auto-play next off");
    } else if ([command isEqual:@"airplayCast"]) {
        [target.pane.canvas.videoHost triggerAirPlayOrRemux];
    } else if ([command isEqual:@"togglePiP"]) {
        [target.pane.canvas.videoHost togglePictureInPicture];
    } else if ([command isEqual:@"abLoop"]) {
        [target.pane.canvas.videoHost cycleABLoop];
    } else if ([command isEqual:@"videoAspect"]) {
        [target.pane.canvas.videoHost cycleAspectRatio];
    } else if ([command isEqual:@"videoRotate"]) {
        [target.pane.canvas.videoHost rotatePreview90];
    } else if ([command isEqual:@"fitVideoWindow"]) {
        [target.pane.canvas.videoHost fitWindowToVideo];
    } else if ([command isEqual:@"prevChapter"]) {
        [target.pane.canvas.videoHost jumpChapter:-1];
    } else if ([command isEqual:@"nextChapter"]) {
        [target.pane.canvas.videoHost jumpChapter:1];
    } else if ([command isEqual:@"subDelayMinus"]) {
        [target.pane.canvas.videoHost adjustSubtitleDelay:-0.25];
    } else if ([command isEqual:@"subDelayPlus"]) {
        [target.pane.canvas.videoHost adjustSubtitleDelay:0.25];
    } else if ([command isEqual:@"subSize"]) {
        [target.pane.canvas.videoHost cycleSubtitleSize];
    } else if ([command isEqual:@"remuxMP4"]) {
        LPRemuxToMP4(target, path);
    } else if ([command isEqual:@"sidebar"]) {
        [target.split toggleSidebar:nil];
        if (!target.openedSingleFile) {
            [NSUserDefaults.standardUserDefaults setBool:target.sidebar.collapsed forKey:@"sidebarCollapsed"];
        }
    } else if ([command isEqual:@"grid"]) {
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
    } else if ([command isEqual:@"search"]) {
        [target.pane setSearchMode:!target.pane.searchVisible];
    } else if ([command isEqual:@"clearFilter"]) {
        target.pane.searchField.stringValue = @"";
        target.pane.searchCount.stringValue = @"";
        if (target.pane.searchVisible) [target.pane setSearchMode:NO];
    } else if ([command isEqual:@"filterCount"]) {
        target.pane.searchCount.stringValue = path;
        target.pane.needsLayout = YES;
    } else if ([command isEqual:@"bg"]) {
        [target.pane applyBackground:path];
    } else if ([command isEqual:@"hud"]) {
        target.pane.hudVisible = [path isEqual:@"1"];
        [target.pane setHudText:target.pane.hud.stringValue];
    } else if ([command isEqual:@"lockZoom"]) {
        target.pane.canvas.zoomLocked = [path isEqual:@"1"];
    } else if ([command isEqual:@"fullscreen"] ||
             ([command isEqual:@"exitFullscreen"] && (target.window.styleMask & NSWindowStyleMaskFullScreen)))
        [target.window toggleFullScreen:nil];
    else if ([command isEqual:@"reveal"] && url) [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[url]];
    else if ([command isEqual:@"copyPath"]) {
        NSMutableArray<NSString *> *diskPaths = [NSMutableArray array];
        for (NSString *p in paths) if (!LPIsPhotoURI(p)) [diskPaths addObject:p];
        if (!diskPaths.count) return;
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        [pb clearContents];
        [pb setString:[diskPaths componentsJoinedByString:@"\n"] forType:NSPasteboardTypeString];
        LPToast(diskPaths.count == 1 ? @"Copied path" : [NSString stringWithFormat:@"Copied %lu paths", (unsigned long)diskPaths.count]);
    } else if ([command isEqual:@"ocr"]) {
        LPOcrImage(target, path);
    } else if ([command isEqual:@"copySubject"]) {
        LPCopySubject(target, path);
    } else if ([command isEqual:@"stripMeta"]) {
        LPStripMetadataPaths(target, paths);
    } else if ([command isEqual:@"crop"]) {
        if (!target.pane.gridVisible && LPCanCropPath(path)) [target.pane beginCrop:path];
    } else if ([command isEqual:@"compare"]) {
        [target.pane beginCompare:paths.count > 1 ? paths : [target selectedPaths]];
    } else if ([command isEqual:@"convert"]) {
        LPPresentConvertSheet(target, paths);
    } else if ([command isEqual:@"compress"]) {
        LPPresentCompressSheet(target, paths);
    } else if ([command isEqual:@"wallpaper"]) {
        LPSetWallpaper(target, path);
    } else if ([command isEqual:@"grabFrame"]) {
        LPGrabVideoFrame(target, path);
    } else if ([command isEqual:@"trimVideo"]) {
        if (target.pane.canvas.videoHost.playingVideo && !target.pane.canvas.videoHost.isAudioOnly) {
            [target.pane.canvas.videoHost toggleTrimMode];
        } else {
            LPPresentTrimVideoSheet(target, path);
        }
    } else if ([command isEqual:@"copy"]) {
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
        LPToast(@"Copied");
    } else if ([command isEqual:@"share"]) {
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
    } else if ([command isEqual:@"deletePhoto"] && isPhotos) {
        LPPhotoDelete(path);
    } else if ([command isEqual:@"deletePhotos"] && paths.count) {
        LPPhotoDeleteMany(paths);
    } else if ([command isEqual:@"favorite"] && isPhotos) {
        if (paths.count > 1) LPPhotoToggleFavoriteMany(paths);
        else LPPhotoToggleFavorite(path);
    } else if ([command isEqual:@"rename"] && !isPhotos) {
        if (paths.count > 1) LPPresentBatchRenameSheet(target, paths);
        else PromptRename(target, path);
    } else if ([command isEqual:@"copyTo"]) {
        LPTransferPathsToFolder(target, paths, NO);
    } else if ([command isEqual:@"moveTo"]) {
        LPTransferPathsToFolder(target, paths, YES);
    } else if ([command isEqual:@"print"]) {
        PrintPhoto(target, path);
    } else if ([command hasPrefix:@"zoom"] || [command isEqual:@"fit"] || command.integerValue > 0) {
        if (target.pane.compareVisible) {
            [target.pane.compareView adjustZoom:command];
            return;
        }
        if (target.pane.gridVisible) {
            if ([command isEqual:@"zoomIn"]) [target.pane.grid scaleTiles:1.18];
            else if ([command isEqual:@"zoomOut"]) [target.pane.grid scaleTiles:1.0 / 1.18];
            else if ([command isEqual:@"fit"]) { target.pane.grid.itemSize = 168; [target.pane.grid scaleTiles:1.0]; }
            return;
        }
        [target.pane.canvas adjust:command.integerValue ? @"percent" : command amount:command.integerValue event:nil];
        if ([command isEqual:@"fit"]) LPToast(@"Fit");
    }
}
