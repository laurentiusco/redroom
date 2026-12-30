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
uint64_t loupe_test_trash(TEXT(file), uint8_t *out, size_t capacity) {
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
    CHECK(host.window.toolbar.items.count == 9);
    CHECK(host.pane.canvas.bounds.size.width > 100);
    CHECK(host.table.bounds.size.width >= 100);
    CHECK(host.inspector.collapsed);
    LPOpen(@[folder]);
    WAIT_FOR(host.table.photoCount == 3 && [host.window.subtitle containsString:@"800 × 480"]);
    CHECK(host.table.rows.count == 5);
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
}

// Exercise the actual window controllers without registering Finder services,
// activating a foreground app or opening a user's saved session.
uint8_t loupe_smoke(uint64_t handle) {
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
        fprintf(stderr, "Loupe window checks passed\n");
    }
    return 0;
}
