#import "Window.h"

LPHost *host;

bool LPEvent(NSString *command, NSString *value, int64_t number) {
    NSCAssert(NSThread.isMainThread, @"UI events run on the main thread");
    return loupe_event(host.handle, UTF8(command), UTF8(value), number);
}

bool LPEventData(NSString *command, NSData *data, int64_t number) {
    NSCAssert(NSThread.isMainThread, @"UI events run on the main thread");
    const uint8_t *bytes = data.length ? (const uint8_t *)data.bytes : (const uint8_t *)"";
    return loupe_event(host.handle, UTF8(command), bytes, data.length, number);
}

void LPOpen(NSArray<NSURL *> *urls) {
    if (urls.count == 1 && urls[0].isFileURL &&
        [urls[0].pathExtension.lowercaseString isEqualToString:@"photoslibrary"]) {
        LPEvent(@"photos", @"ph://all", 0);
        return;
    }
    NSMutableArray<NSString *> *paths = [NSMutableArray arrayWithCapacity:urls.count];
    for (NSURL *url in urls) if (url.isFileURL) [paths addObject:url.path.stringByStandardizingPath];
    if (paths.count) LPEventData(@"open", LPEncodePaths(paths), 0);
}

static NSArray *Files(NSPasteboard *board) {
    return [board readObjectsForClasses:@[NSURL.class] options:@{NSPasteboardURLReadingFileURLsOnlyKey: @YES}];
}

@implementation LPHost
- (void)prepareWindow {
    self.menus = [@{@"": [NSMenu new], @"zoom": [NSMenu new]} mutableCopy];
    self.commands = [NSMutableDictionary dictionary];
    self.buttons = [NSMutableDictionary dictionary];
    self.order = [NSMutableArray array];
    [self buildWindow];
    LPEvent(@"configure", @"", 0);
    NSApp.mainMenu = self.menus[@""];
    [self attachToolbar];
}

- (void)applicationWillFinishLaunching:(NSNotification *)note {
    [self prepareWindow];
    NSApp.servicesProvider = self;
}

- (void)applicationDidFinishLaunching:(NSNotification *)note {
    [self.window makeKeyAndOrderFront:nil];
    [NSApp activate];
    NSMutableArray *urls = [NSMutableArray array];
    NSArray *args = NSProcessInfo.processInfo.arguments;
    for (NSUInteger i = 1; i < args.count; i++) {
        NSString *path = [args[i] stringByExpandingTildeInPath];
        if (![path hasPrefix:@"-"] && [NSFileManager.defaultManager fileExistsAtPath:path])
            [urls addObject:[NSURL fileURLWithPath:path]];
    }
    if (urls.count) LPOpen(urls);
    else LPEvent(@"restore", @"", 0);
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *event) {
        if (event.window != host.window || event.window.attachedSheet ||
            [event.window.firstResponder isKindOfClass:NSTextView.class]) return event;
        NSEventModifierFlags flags = event.modifierFlags & (NSEventModifierFlagShift |
            NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption);
        NSString *mods = @"";
        if (flags == NSEventModifierFlagShift) mods = @"shift";
        else if (flags == (NSEventModifierFlagCommand | NSEventModifierFlagShift)) mods = @"plus";
        else if (flags) return event;
        return LPEvent(@"key", mods, event.keyCode) ? nil : event;
    }];
}

- (void)application:(NSApplication *)application openURLs:(NSArray<NSURL *> *)urls { LPOpen(urls); }
- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)app { return YES; }
- (void)applicationWillTerminate:(NSNotification *)note { LPStopWatch(); }
- (void)openInLoupe:(NSPasteboard *)pb userData:(NSString *)data error:(NSString **)error {
    LPOpen(Files(pb));
    [NSApp activate];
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
    LPOpen(urls);
    return urls.count > 0;
}

- (BOOL)validateMenuItem:(NSMenuItem *)item {
    NSString *command = item.identifier;
    if ([command isEqual:@"undo"]) return ![item.title isEqual:@"Undo"];
    if ([command isEqual:@"clear"]) return self.menus[@"recent"].numberOfItems > 1;
    if ([command isEqual:@"play"]) return self.table.photoCount > 1;
    BOOL isPhotos = LPIsPhotoURI(self.current);
    if (isPhotos && ([@[@"reveal", @"left", @"right", @"recursive"] containsObject:command])) return NO;
    static NSSet<NSString *> *photoCommands;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        photoCommands = [NSSet setWithArray:@[@"copy", @"trash", @"reveal", @"left", @"right",
            @"fit", @"zoomIn", @"zoomOut", @"100", @"previous", @"next", @"first", @"last"]];
    });
    if ([photoCommands containsObject:command]) return self.table.photoCount > 0;
    return YES;
}

- (void)send:(id)sender {
    NSString *command = [sender identifier];
    id target = [sender isKindOfClass:NSMenuItem.class] ? [sender representedObject] : nil;
    if ([command isEqual:@"zoom"]) {
        [self.menus[@"zoom"] popUpMenuPositioningItem:nil atLocation:NSZeroPoint inView:sender];
    } else if ([command isEqual:@"openWith"]) {
        [NSWorkspace.sharedWorkspace openURLs:@[target[0]] withApplicationAtURL:target[1]
            configuration:NSWorkspaceOpenConfiguration.configuration completionHandler:nil];
    } else LPEvent(command, target ?: @"", 0);
}
@end

void loupe_timer(int64_t seconds) {
    [host.timer invalidate];
    if (seconds <= 0) { host.timer = nil; return; }
    host.timer = [NSTimer scheduledTimerWithTimeInterval:seconds repeats:NO block:^(NSTimer *timer) {
        LPEvent(@"tick", @"", 0);
    }];
}

void loupe_clear_canvas(void) { [host.pane.canvas show:nil path:nil fade:NO]; }

void loupe_keep(TEXT(file), TEXT(previous), TEXT(next)) {
    host.current = STRING(file);
    [host.images keepFull:@[host.current, STRING(previous), STRING(next)]];
    if (!fileLength) loupe_clear_canvas();
}

bool loupe_present(TEXT(file), bool full, bool fade) {
    NSString *path = STRING(file);
    LPImage *image = [host.images cached:path full:full];
    if (!image) return false;
    [host.pane.canvas show:image path:path fade:fade];
    host.window.subtitle = [NSString stringWithFormat:@"%@  ·  %.0f × %.0f", host.subtitle,
                            image.pixels.width, image.pixels.height];
    return true;
}

void loupe_after(int64_t milliseconds, int64_t ticket) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, milliseconds * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        LPEvent(@"decode", @"", ticket);
    });
}

void loupe_request(TEXT(file), bool full, int64_t ticket) {
    NSString *path = STRING(file);
    if (!ticket) {
        [host.images request:path full:full priority:NSOperationQueuePriorityLow completion:nil];
        return;
    }
    [host.images request:path full:full priority:NSOperationQueuePriorityVeryHigh completion:^(LPImage *image) {
        // Cache hits are synchronous. Queue the callback after Blood has put
        // its state back so the same viewer is never borrowed recursively.
        dispatch_async(dispatch_get_main_queue(), ^{ LPEvent(full ? @"decoded" : @"preview", path, ticket); });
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
        host = [LPHost new];
        host.handle = handle;
        NSApp.delegate = host;
        [NSApp run];
        host = nil;
        return 0;
    }
}
