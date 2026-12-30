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
    self.order = [NSMutableArray array];
    [self buildWindow];
    [self dispatch:@"configure" value:@"" number:buildMenus ? 0 : 1];
    if (buildMenus) NSApp.mainMenu = appDelegate.menus[@""];
    [self attachToolbar];
}

- (BOOL)dispatch:(NSString *)command value:(NSString *)value number:(int64_t)number {
    return LPRunOnHost(self, ^BOOL {
        return loupe_event(self.handle, UTF8(command), UTF8(value), number);
    });
}

- (BOOL)dispatchData:(NSString *)command data:(NSData *)data number:(int64_t)number {
    return LPRunOnHost(self, ^BOOL {
        const uint8_t *bytes = data.length ? (const uint8_t *)data.bytes : (const uint8_t *)"";
        return loupe_event(self.handle, UTF8(command), bytes, data.length, number);
    });
}

- (void)openURLs:(NSArray<NSURL *> *)urls {
    if (urls.count == 1 && urls[0].isFileURL &&
        [urls[0].pathExtension.lowercaseString isEqualToString:@"photoslibrary"]) {
        [self dispatch:@"photos" value:@"ph://all" number:0];
        return;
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
        loupe_drop_viewer(self.handle);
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

- (void)send:(id)sender {
    NSString *command = [sender identifier];
    id target = [sender isKindOfClass:NSMenuItem.class] ? [sender representedObject] : nil;
    if ([command isEqual:@"zoom"]) {
        [appDelegate.menus[@"zoom"] popUpMenuPositioningItem:nil atLocation:NSZeroPoint inView:sender];
    } else if ([command isEqual:@"openWith"]) {
        [NSWorkspace.sharedWorkspace openURLs:@[target[0]] withApplicationAtURL:target[1]
            configuration:NSWorkspaceOpenConfiguration.configuration completionHandler:nil];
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
        [w.window setFrameAutosaveName:@"LoupeMainWindow"];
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

    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event) {
        LPHost *winHost = [event.window.delegate isKindOfClass:LPHost.class] ? (LPHost *)event.window.delegate : nil;
        if (!winHost || event.window.attachedSheet ||
            [event.window.firstResponder isKindOfClass:NSTextView.class]) return event;
        NSEventModifierFlags flags = event.modifierFlags & (NSEventModifierFlagShift |
            NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption);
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
        uint64_t h = loupe_new_viewer();
        if (h) target = [self spawnWindowWithHandle:h ownsHandle:YES cascade:NO];
    }
    [target openURLs:urls];
}
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app { return YES; }
- (void)applicationWillTerminate:(NSNotification *)note {
    for (LPHost *w in [self.windows copy]) [w stopWatch];
}
- (void)openInLoupe:(NSPasteboard *)pb userData:(NSString *)data error:(NSString **)error {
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
    if ([command isEqual:@"undo"]) return ![item.title isEqual:@"Undo"];
    if ([command isEqual:@"clear"]) return self.menus[@"recent"].numberOfItems > 1;
    if ([command isEqual:@"play"]) return target.table.photoCount > 1;
    BOOL isPhotos = LPIsPhotoURI(target.current);
    BOOL isVideo = LPIsVideoPath(target.current);
    if ([command isEqual:@"favorite"]) return isPhotos && target.table.photoCount > 0;
    if (isPhotos && ([@[@"reveal", @"left", @"right", @"recursive", @"rename", @"copyTo", @"moveTo"] containsObject:command]))
        return NO;
    if (isVideo && ([@[@"left", @"right", @"print"] containsObject:command])) return NO;
    static NSSet<NSString *> *photoCommands;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        photoCommands = [NSSet setWithArray:@[@"copy", @"trash", @"reveal", @"left", @"right", @"rename",
            @"copyTo", @"moveTo", @"print", @"fit", @"zoomIn", @"zoomOut", @"100", @"lockZoom", @"grid",
            @"previous", @"next", @"first", @"last"]];
    });
    if ([photoCommands containsObject:command]) return target.table.photoCount > 0;
    return YES;
}

- (void)send:(id)sender {
    LPHost *target = self.active ?: self.windows.firstObject;
    if (!target && [[sender identifier] isEqual:@"newWindow"]) {
        uint64_t h = loupe_new_viewer();
        if (h) [self spawnWindowWithHandle:h ownsHandle:YES cascade:NO];
        return;
    }
    [target send:sender];
}
@end

void loupe_timer(int64_t seconds) {
    LPHost *target = host;
    [target.timer invalidate];
    if (seconds <= 0) { target.timer = nil; return; }
    __weak LPHost *weakTarget = target;
    target.timer = [NSTimer scheduledTimerWithTimeInterval:seconds repeats:NO block:^(NSTimer *timer) {
        [weakTarget dispatch:@"tick" value:@"" number:0];
    }];
}

void loupe_clear_canvas(void) {
    [host.pane.canvas stopMedia];
    [host.pane.canvas show:nil path:nil fade:NO];
    [host.histogram updateWithBins:nil];
}

void loupe_keep(TEXT(file), TEXT(previous), TEXT(next)) {
    host.current = STRING(file);
    [host.images keepFull:@[host.current, STRING(previous), STRING(next)]];
    if (!fileLength) loupe_clear_canvas();
}

bool loupe_present(TEXT(file), bool full, bool fade) {
    LPHost *target = host;
    NSString *path = STRING(file);
    if (full && LPIsVideoPath(path)) {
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

void loupe_after(int64_t milliseconds, int64_t ticket) {
    LPHost *target = host;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, milliseconds * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        [target dispatch:@"decode" value:@"" number:ticket];
    });
}

void loupe_request(TEXT(file), bool full, int64_t ticket) {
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

void loupe_invalidate(TEXT(file)) {
    NSString *path = STRING(file);
    [host.images invalidate:path];
    NSUInteger row = [host.table.rows indexOfObject:path];
    if (row != NSNotFound) [host.table reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:row]
                                                columnIndexes:[NSIndexSet indexSetWithIndex:0]];
}

uint8_t loupe_run(uint64_t handle) {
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
