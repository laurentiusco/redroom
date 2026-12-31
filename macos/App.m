#import "Window.h"

LPHost *host;
LPApp *appDelegate;

BOOL LPRunOnHost(LPHost *target, BOOL (^block)(void)) {
    NSCAssert(NSThread.isMainThread, @"UI events run on the main thread");
    if (!target) return NO;
    LPHost *prev = host;
    host = target;
    BOOL ok = block();
    host = prev;
    return ok;
}

bool LPEvent(NSString *command, NSString *value, int64_t number) {
    return [host dispatch:command value:value number:number];
}

bool LPEventData(NSString *command, NSData *data, int64_t number) {
    return [host dispatchData:command data:data number:number];
}

void LPOpen(NSArray<NSURL *> *urls) {
    LPHost *target = host ?: appDelegate.active ?: appDelegate.windows.firstObject;
    [target openURLs:urls];
}

static NSArray *Files(NSPasteboard *board) {
    return [board readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
}

@implementation LPHost
- (void)prepareWindow:(BOOL)buildMenus {
    if (!appDelegate) {
        appDelegate = [LPApp new];
        appDelegate.windows = [NSMutableArray array];
    }
    if (!appDelegate.menus) {
        appDelegate.menus = [@{@"": [NSMenu new], @"zoom": [NSMenu new]} mutableCopy];
        appDelegate.commands = [NSMutableDictionary dictionary];
    }
    self.buttons = [NSMutableDictionary dictionary];
    self.toolbarItems = [NSMutableDictionary dictionary];
    self.order = [NSMutableArray array];
    self.selectedIndices = [NSMutableIndexSet indexSet];
    self.selectionAnchor = -1;
    [self buildWindow];
    [self dispatch:@"configure" value:@"" number:buildMenus ? 0 : 1];
    if (buildMenus) NSApp.mainMenu = appDelegate.menus[@""];
    [self attachToolbar];
}

- (BOOL)dispatch:(NSString *)command value:(NSString *)value number:(int64_t)number {
    return LPRunOnHost(self, ^BOOL {
        return redroom_event(self.handle, UTF8(command), UTF8(value), number);
    });
}

- (BOOL)dispatchData:(NSString *)command data:(NSData *)data number:(int64_t)number {
    return LPRunOnHost(self, ^BOOL {
        const uint8_t *bytes = data.length ? (const uint8_t *)data.bytes : (const uint8_t *)"";
        return redroom_event(self.handle, UTF8(command), bytes, data.length, number);
    });
}

- (void)openURLs:(NSArray<NSURL *> *)urls {
    if (urls.count == 1 && urls[0].isFileURL) {
        NSString *ext = urls[0].pathExtension.lowercaseString;
        if ([ext isEqualToString:@"photoslibrary"]) {
            [self dispatch:@"photos" value:@"ph://all" number:0];
            return;
        }
        if (([ext isEqualToString:@"srt"] || [ext isEqualToString:@"vtt"]) &&
            self.pane.canvas.videoHost.playingVideo) {
            if ([self.pane.canvas.videoHost loadSubtitleURL:urls[0]])
                LPRunOnHost(self, ^BOOL { LPToast([@"Loaded " stringByAppendingString:urls[0].lastPathComponent]); return YES; });
            return;
        }
    }
    NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:urls.count];
    for (NSURL *url in urls) if (url.isFileURL) [paths addObject:url.path.stringByStandardizingPath];
    if (paths.count) [self dispatchData:@"open" data:LPEncodePaths(paths) number:0];
}

- (void)stopWatch {
    LPPhotoStopWatchHost(self);
    if (!_watchStream) return;
    FSEventStreamStop(_watchStream);
    FSEventStreamInvalidate(_watchStream);
    FSEventStreamRelease(_watchStream);
    _watchStream = NULL;
}

- (void)windowDidBecomeKey:(NSNotification *)note {
    appDelegate.active = self;
    host = self;
    [self dispatch:@"sync" value:@"" number:0];
}

- (void)windowWillClose:(NSNotification *)note {
    [self.timer invalidate];
    self.timer = nil;
    [self.pane.canvas stopMedia];
    [self stopWatch];
    if (self.ownsHandle && self.handle) {
        redroom_drop_viewer(self.handle);
        self.handle = 0;
    }
    [appDelegate.windows removeObject:self];
    if (appDelegate.active == self) appDelegate.active = appDelegate.windows.firstObject;
    if (host == self) host = appDelegate.active;
}

- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    if (sender.draggingSource == self.table) return NSDragOperationNone;
    self.pane.layer.borderColor = NSColor.controlAccentColor.CGColor;
    self.pane.layer.borderWidth = 3;
    return NSDragOperationCopy;
}
- (void)draggingExited:(id<NSDraggingInfo>)sender { self.pane.layer.borderWidth = 0; }
- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    self.pane.layer.borderWidth = 0;
    NSArray *urls = Files(sender.draggingPasteboard);
    [self openURLs:urls];
    return urls.count > 0;
}

- (NSArray<NSString *> *)selectedPaths {
    NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:MAX((NSUInteger)1, _selectedIndices.count)];
    [_selectedIndices enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL *stop) {
        NSString *p = [self.table pathForPhoto:idx];
        if (p.length) [out addObject:p];
    }];
    if (!out.count && self.current.length) [out addObject:self.current];
    return out;
}

- (void)setSingleSelection:(NSUInteger)index {
    [_selectedIndices removeAllIndexes];
    if (index < self.table.photoCount) {
        [_selectedIndices addIndex:index];
        _selectionAnchor = (NSInteger)index;
    } else {
        _selectionAnchor = -1;
    }
    [self syncSelectionUI];
}

- (void)modifySelectionAt:(NSUInteger)index modifiers:(NSEventModifierFlags)flags {
    if (index >= self.table.photoCount) return;
    if (flags & NSEventModifierFlagCommand) {
        if ([_selectedIndices containsIndex:index]) {
            if (_selectedIndices.count > 1) [_selectedIndices removeIndex:index];
        } else {
            [_selectedIndices addIndex:index];
        }
        _selectionAnchor = (NSInteger)index;
        [self syncSelectionUI];
        if (_selectedIndices.count == 1) [self dispatch:@"select" value:@"" number:(int64_t)_selectedIndices.firstIndex];
    } else if (flags & NSEventModifierFlagShift) {
        NSUInteger anchor = (_selectionAnchor >= 0 && (NSUInteger)_selectionAnchor < self.table.photoCount)
            ? (NSUInteger)_selectionAnchor : index;
        NSUInteger lo = MIN(anchor, index), hi = MAX(anchor, index);
        [_selectedIndices removeAllIndexes];
        [_selectedIndices addIndexesInRange:NSMakeRange(lo, hi - lo + 1)];
        [self syncSelectionUI];
    } else {
        [self setSingleSelection:index];
        [self dispatch:@"select" value:@"" number:(int64_t)index];
    }
}

- (void)selectAllPhotos {
    if (!self.table.photoCount) return;
    [_selectedIndices removeAllIndexes];
    [_selectedIndices addIndexesInRange:NSMakeRange(0, self.table.photoCount)];
    _selectionAnchor = 0;
    [self syncSelectionUI];
}

- (void)clearMultiSelection {
    if (_selectedIndices.count <= 1) return;
    NSUInteger keep = _selectedIndices.firstIndex;
    if (self.current.length) {
        NSUInteger curIdx = [self.table.rows indexOfObject:self.current];
        if (curIdx != NSNotFound) {
            for (NSUInteger i = 0; i < self.table.photoCount; i++) {
                if ([self.table rowForPhoto:i] == (NSInteger)curIdx) { keep = i; break; }
            }
        }
    }
    [self setSingleSelection:keep];
}

- (void)syncSelectionUI {
    [self.table syncSelection:_selectedIndices];
    [self.pane.grid syncSelection:_selectedIndices];
    [self.pane updateBulkBar:_selectedIndices.count > 1 ? [self selectedPaths] : nil];
}

- (void)send:(id)sender {
    NSString *command = [sender identifier];
    id target = [sender isKindOfClass:NSMenuItem.class] ? [sender representedObject] : nil;
    if ([command isEqual:@"zoom"]) {
        [appDelegate.menus[@"zoom"] popUpMenuPositioningItem:nil atLocation:NSZeroPoint inView:sender];
    } else if ([command isEqual:@"openWith"]) {
        [NSWorkspace.sharedWorkspace openURLs:@[target[0]] withApplicationAtURL:target[1]
            configuration:NSWorkspaceOpenConfiguration.configuration completionHandler:nil];
    } else if ([target isKindOfClass:NSArray.class]) {
        [self dispatchData:command data:LPEncodePaths(target) number:0];
    } else if (!target && self.selectedIndices.count > 1) {
        static NSSet<NSString *> *bulkCmds;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            bulkCmds = [NSSet setWithArray:@[@"left", @"right", @"flipH", @"flipV", @"trash", @"convert", @"compress",
                @"rename", @"copyTo", @"moveTo", @"stripMeta", @"compare", @"share", @"favorite", @"copy", @"copyPath"]];
        });
        if ([bulkCmds containsObject:command]) {
            [self dispatchData:command data:LPEncodePaths([self selectedPaths]) number:0];
            return;
        }
        [self dispatch:command value:@"" number:0];
    } else [self dispatch:command value:target ?: @"" number:0];
}
@end

@implementation LPApp
- (LPHost *)spawnWindowWithHandle:(uint64_t)handle ownsHandle:(BOOL)owns cascade:(BOOL)cascade {
    BOOL first = (self.windows.count == 0);
    LPHost *w = [LPHost new];
    w.handle = handle;
    w.ownsHandle = owns;
    [self.windows addObject:w];
    self.active = w;
    host = w;
    [w prepareWindow:first];
    if (first) {
        [w.window setFrameAutosaveName:@"RedroomMainWindow"];
    } else if (cascade && self.windows.count > 1) {
        NSWindow *prev = self.windows[self.windows.count - 2].window;
        NSPoint pt = [prev cascadeTopLeftFromPoint:NSMakePoint(prev.frame.origin.x, NSMaxY(prev.frame))];
        [w.window setFrameTopLeftPoint:pt];
    }
    [w.window makeKeyAndOrderFront:nil];
    return w;
}

- (void)applicationWillFinishLaunching:(NSNotification *)note {
    NSApp.servicesProvider = self;
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    LPHost *primary = self.windows.firstObject;
    [primary.window makeKeyAndOrderFront:nil];
    [NSApp activate];
    NSMutableArray *urls = [NSMutableArray array];
    NSArray *args = NSProcessInfo.processInfo.arguments;
    for (NSUInteger i = 1; i < args.count; i++) {
        NSString *path = [args[i] stringByExpandingTildeInPath];
        if (![path hasPrefix:@"-"] && [NSFileManager.defaultManager fileExistsAtPath:path])
            [urls addObject:[NSURL fileURLWithPath:path]];
    }
    if (urls.count) [primary openURLs:urls];
    else [primary dispatch:@"restore" value:@"" number:0];

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (!primary.window.attachedSheet) LPPresentDefaultViewerPrompt(primary, YES);
    });

    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event) {
        LPHost *winHost = [event.window.delegate isKindOfClass:LPHost.class] ? (LPHost *)event.window.delegate : nil;
        if (!winHost || event.window.attachedSheet ||
            [event.window.firstResponder isKindOfClass:NSTextView.class]) return event;
        NSEventModifierFlags flags = event.modifierFlags & (NSEventModifierFlagShift |
            NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption);
        if (!flags && event.keyCode == 53) {
            if (winHost.pane.cropVisible) { [winHost.pane endCrop]; return nil; }
            if (winHost.pane.compareVisible) { [winHost.pane endCompare]; return nil; }
            if (winHost.selectedIndices.count > 1) { [winHost clearMultiSelection]; return nil; }
        }
        if (winHost.pane.cropVisible) return event;
        if (!winHost.pane.gridVisible && !winHost.pane.compareVisible &&
            winHost.pane.canvas.videoHost.playingVideo &&
            [winHost.pane.canvas.videoHost handleKeyEvent:event]) return nil;
        NSString *mods = @"";
        if (flags == NSEventModifierFlagShift) mods = @"shift";
        else if (flags == (NSEventModifierFlagCommand | NSEventModifierFlagShift)) mods = @"plus";
        else if (flags) return event;
        if (!flags && winHost.pane.gridVisible && [winHost.pane.grid handleKeyCode:event.keyCode]) return nil;
        return [winHost dispatch:@"key" value:mods number:event.keyCode] ? nil : event;
    }];
}

- (void)application:(NSApplication *)application openURLs:(NSArray<NSURL *> *)urls {
    LPHost *target = self.active ?: self.windows.firstObject;
    if (!target) {
        uint64_t h = redroom_new_viewer();
        if (h) target = [self spawnWindowWithHandle:h ownsHandle:YES cascade:NO];
    }
    [target openURLs:urls];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app { return YES; }
- (void)applicationWillTerminate:(NSNotification *)note {
    for (LPHost *w in [self.windows copy]) [w stopWatch];
}
- (void)openInRedroom:(NSPasteboard *)pb userData:(NSString *)data error:(NSString **)error {
    [(self.active ?: self.windows.firstObject) openURLs:Files(pb)];
    [NSApp activate];
}

- (void)menuNeedsUpdate:(NSMenu *)menu {
    if (menu == self.menus[@"photos"]) LPPhotoPopulateMenu(menu);
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    LPHost *target = self.active ?: self.windows.firstObject;
    if (!target) return NO;
    NSString *command = item.identifier;
    NSUInteger count = target.table.photoCount;
    BOOL hasPhoto = count > 0;
    NSArray<NSString *> *sel = hasPhoto ? [target selectedPaths] : @[];
    BOOL bulk = sel.count > 1;
    NSString *cur = hasPhoto ? target.current : nil;
    BOOL isPhotos = LPIsPhotoURI(cur);
    BOOL isVideo = hasPhoto && LPIsVideoPath(cur);
    BOOL isAudio = hasPhoto && LPIsAudioPath(cur);
    BOOL isMedia = isVideo || isAudio || target.pane.canvas.videoHost.playingVideo;
    BOOL inGrid = target.pane.gridVisible;
    BOOL inCompare = target.pane.compareVisible;

    if ([command isEqual:@"undo"]) return ![item.title isEqual:@"Undo"];
    if ([command isEqual:@"clear"]) return self.menus[@"recent"].numberOfItems > 1;
    if ([command isEqual:@"selectAll"]) return count > 1;
    if ([command isEqual:@"play"] || [command isEqual:@"previous"] || [command isEqual:@"next"] ||
        [command isEqual:@"first"] || [command isEqual:@"last"]) return count > 1 && !inCompare;
    if ([command isEqual:@"compare"]) {
        NSUInteger imgs = 0;
        for (NSString *p in sel) if (!LPIsMediaPlaybackPath(p)) imgs++;
        return imgs >= 2 && imgs <= 4;
    }
    if ([command isEqual:@"favorite"]) {
        if (!bulk) return isPhotos && LPPhotoCanFavorite(cur);
        for (NSString *p in sel) if (LPIsPhotoURI(p) && LPPhotoCanFavorite(p)) return YES;
        return NO;
    }
    if ([command isEqual:@"recursive"]) return !isPhotos;
    if ([command isEqual:@"left"] || [command isEqual:@"right"] ||
        [command isEqual:@"flipH"] || [command isEqual:@"flipV"]) {
        if (!bulk) return LPCanRotatePath(cur);
        for (NSString *p in sel) if (LPCanRotatePath(p)) return YES;
        return NO;
    }
    if ([command isEqual:@"crop"]) return !bulk && !inGrid && LPCanCropPath(cur);
    if ([command isEqual:@"stripMeta"]) {
        if (!bulk) return LPCanStripPath(cur);
        for (NSString *p in sel) if (LPCanStripPath(p)) return YES;
        return NO;
    }
    if ([command isEqual:@"convert"]) {
        if (!hasPhoto) return NO;
        if (bulk) { for (NSString *p in sel) if (!LPIsMediaPlaybackPath(p)) return YES; return NO; }
        return !isAudio && (!isVideo || !LPIsDemuxedPath(cur));
    }
    if ([command isEqual:@"compress"]) {
        if (!hasPhoto) return NO;
        if (bulk) {
            for (NSString *p in sel) if (!LPIsAudioPath(p) && !LPIsStreamURL(p)) return YES;
            return NO;
        }
        return !isAudio && !LPIsStreamURL(cur);
    }
    if ([command isEqual:@"remuxMP4"]) return !bulk && LPCanReadDiskFile(cur) && isVideo && LPIsDemuxedPath(cur);
    if ([command isEqual:@"airplayCast"] || [command isEqual:@"abLoop"] ||
        [command isEqual:@"prevChapter"] || [command isEqual:@"nextChapter"] ||
        [command isEqual:@"subDelayMinus"] || [command isEqual:@"subDelayPlus"] || [command isEqual:@"subSize"])
        return target.pane.canvas.videoHost.playingVideo && !inGrid;
    if ([command isEqual:@"togglePiP"] || [command isEqual:@"videoAspect"] ||
        [command isEqual:@"videoRotate"] || [command isEqual:@"fitVideoWindow"])
        return target.pane.canvas.videoHost.playingVideo && !target.pane.canvas.videoHost.isAudioOnly && !inGrid;
    if ([command isEqual:@"ocr"] || [command isEqual:@"copySubject"]) return hasPhoto && !bulk && !isMedia;
    if ([command isEqual:@"wallpaper"]) return !bulk && LPCanReadDiskFile(cur) && !isMedia && !LPIsSVGPath(cur);
    if ([command isEqual:@"grabFrame"]) return !bulk && target.pane.canvas.videoHost.playingVideo && !target.pane.canvas.videoHost.isAudioOnly && !inGrid;
    if ([command isEqual:@"trimVideo"]) return hasPhoto && !bulk && isVideo && !isPhotos && !LPIsStreamURL(cur) && !inGrid;
    if ([command isEqual:@"rename"]) {
        if (!bulk) return LPCanModifyDiskFile(cur);
        NSUInteger mod = 0;
        for (NSString *p in sel) if (LPCanModifyDiskFile(p)) mod++;
        return mod >= 2;
    }
    if ([command isEqual:@"moveTo"]) {
        if (!bulk) return LPCanModifyDiskFile(cur);
        for (NSString *p in sel) if (LPCanModifyDiskFile(p)) return YES;
        return NO;
    }
    if ([command isEqual:@"copyTo"] || [command isEqual:@"copyPath"]) {
        if (!bulk) return LPCanReadDiskFile(cur);
        for (NSString *p in sel) if (LPCanReadDiskFile(p)) return YES;
        return NO;
    }
    if ([command isEqual:@"reveal"]) return !bulk && LPCanReadDiskFile(cur);
    if ([command isEqual:@"trash"]) {
        if (!bulk) return isPhotos ? LPPhotoCanDelete(cur) : LPCanModifyDiskFile(cur);
        for (NSString *p in sel) {
            if (LPIsPhotoURI(p) ? LPPhotoCanDelete(p) : LPCanModifyDiskFile(p)) return YES;
        }
        return NO;
    }
    if ([command isEqual:@"copy"]) return hasPhoto && (isPhotos || LPCanReadDiskFile(cur));
    if ([command isEqual:@"print"]) return hasPhoto && !bulk && !isMedia;
    if ([command isEqual:@"zoomIn"] || [command isEqual:@"zoomOut"] || [command isEqual:@"fit"])
        return hasPhoto && (!isMedia || inGrid || inCompare);
    if ([command isEqual:@"100"]) return hasPhoto && !isMedia && (!inGrid || inCompare);
    if ([command isEqual:@"lockZoom"]) return hasPhoto && !isMedia && !inGrid && !inCompare;
    if ([command isEqual:@"grid"]) return hasPhoto;
    if ([command isEqual:@"search"]) return hasPhoto || target.pane.searchVisible;
    return YES;
}

- (void)send:(id)sender {
    LPHost *target = self.active ?: self.windows.firstObject;
    if (!target && [[sender identifier] isEqual:@"newWindow"]) {
        uint64_t h = redroom_new_viewer();
        if (h) [self spawnWindowWithHandle:h ownsHandle:YES cascade:NO];
        return;
    }
    [target send:sender];
}
@end

void redroom_timer(int64_t seconds) {
    LPHost *target = host;
    [target.timer invalidate];
    if (seconds <= 0) { target.timer = nil; return; }
    __weak LPHost *weakTarget = target;
    target.timer = [NSTimer scheduledTimerWithTimeInterval:seconds repeats:NO block:^(NSTimer *timer) {
        [weakTarget dispatch:@"tick" value:@"" number:0];
    }];
}

void redroom_clear_canvas(void) {
    [host.pane.canvas stopMedia];
    [host.pane.canvas show:nil path:nil fade:NO];
    [host.histogram updateWithBins:nil];
}

void redroom_keep(TEXT(file), TEXT(previous), TEXT(next)) {
    host.current = STRING(file);
    [host.images keepFull:@[host.current, STRING(previous), STRING(next)]];
    if (!fileLength) redroom_clear_canvas();
}

bool redroom_present(TEXT(file), bool full, bool fade) {
    LPHost *target = host;
    NSString *path = STRING(file);
    if (full && LPIsMediaPlaybackPath(path)) {
        [target.pane.canvas showVideo:path];
        LPImage *thumb = [target.images cached:path full:NO];
        if (thumb && thumb.duration > 0) {
            target.window.subtitle = [NSString stringWithFormat:@"%@  ·  %@", target.subtitle, LPFormatDuration(thumb.duration)];
        }
        [target.histogram updateWithBins:nil];
        return true;
    }
    LPImage *image = [target.images cached:path full:full];
    if (!image) return false;
    [target.pane.canvas show:image path:path fade:fade];
    target.window.subtitle = [NSString stringWithFormat:@"%@  ·  %.0f × %.0f", target.subtitle,
                              image.pixels.width, image.pixels.height];
    if (!target.inspector.collapsed && image.image) {
        LPComputeHistogram(image.image, ^(NSData *bins) {
            if ([target.current isEqual:path]) [target.histogram updateWithBins:bins];
        });
    }
    return true;
}

void redroom_after(int64_t milliseconds, int64_t ticket) {
    LPHost *target = host;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, milliseconds * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        [target dispatch:@"decode" value:@"" number:ticket];
    });
}

void redroom_request(TEXT(file), bool full, int64_t ticket) {
    LPHost *target = host;
    NSString *path = STRING(file);
    if (!ticket) {
        [target.images request:path full:full priority:NSOperationQueuePriorityLow completion:nil];
        return;
    }
    [target.images request:path full:full priority:NSOperationQueuePriorityVeryHigh completion:^(LPImage *image) {
        dispatch_async(dispatch_get_main_queue(), ^{ [target dispatch:full ? @"decoded" : @"preview" value:path number:ticket]; });
    }];
}

void redroom_invalidate(TEXT(file)) {
    NSString *path = STRING(file);
    [host.images invalidate:path];
    NSUInteger row = [host.table.rows indexOfObject:path];
    if (row != NSNotFound) [host.table reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:row]
                                                columnIndexes:[NSIndexSet indexSetWithIndex:0]];
    [host.pane.grid reloadPhoto:path];
}

uint8_t redroom_run(uint64_t handle) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        NSApp.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        NSWindow.allowsAutomaticWindowTabbing = NO;
        appDelegate = [LPApp new];
        appDelegate.windows = [NSMutableArray array];
        NSApp.delegate = appDelegate;
        [appDelegate spawnWindowWithHandle:handle ownsHandle:NO cascade:NO];
        [NSApp run];
        appDelegate = nil;
        host = nil;
        return 0;
    }
}
