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
    CHECK(host.window.toolbar.items.count == 8);
    CHECK(host.pane.canvas.bounds.size.width > 100);
    CHECK(host.table.bounds.size.width >= 100);
    CHECK(host.inspector.collapsed);
    LPOpen(@[folder]);
    WAIT_FOR(host.table.indices.count == 3 && [host.window.subtitle containsString:@"800 × 480"]);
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
    CHECK([host.commands[@"undo"].title isEqual:@"Undo Rotate"]);
    WAIT_FOR([host.window.subtitle containsString:@"480 × 800"] && [host.info.string containsString:@"480 × 800"]);
    CHECK(LPEvent(@"undo", @"", 0));
    CHECK([host.commands[@"undo"].title isEqual:@"Undo"]);
    WAIT_FOR([host.window.subtitle containsString:@"800 × 480"]);
    CHECK(LPEvent(@"100", @"", 0));
    WAIT_FOR(fabs(host.window.backingScaleFactor * host.pane.canvas.magnification - 1.0) < 0.001);

    CHECK(LPEvent(@"trash", @"", 0));
    CHECK([host.commands[@"undo"].title isEqual:@"Undo Move to Trash"]);
    CHECK(![NSFileManager.defaultManager fileExistsAtPath:first.path]);
    CHECK([host.window.title isEqual:@"photo10.png"]);
    CHECK(LPEvent(@"undo", @"", 0));
    CHECK([NSFileManager.defaultManager fileExistsAtPath:first.path]);
    CHECK([host.window.title isEqual:@"photo2.jpg"]);

    CHECK(LPEvent(@"recursive", @"", 0));
    WAIT_FOR(host.table.indices.count == 2);
    CHECK([host.window.title isEqual:@"photo2.jpg"]);
    CHECK(LPEvent(@"recursive", @"", 0));
    WAIT_FOR(host.table.indices.count == 3);

    // A single file shows siblings. A later Finder selection wins over a
    // pending scan, and a folder refresh preserves the current path.
    LPOpen(@[second]);
    WAIT_FOR(host.table.indices.count == 2);
    CHECK([host.window.title isEqual:@"photo10.png"]);
    CHECK([NSFileManager.defaultManager copyItemAtURL:second toURL:[folder URLByAppendingPathComponent:@"a.png"] error:nil]);
    CHECK(LPEvent(@"changed", @"", 0));
    WAIT_FOR(host.table.indices.count == 3);
    CHECK([host.window.title isEqual:@"photo10.png"]);
    LPOpen(@[folder]);
    LPOpen(@[first, nested]);
    WAIT_FOR(host.table.indices.count == 2);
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
        host = [LPHost new];
        host.handle = handle;
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"includeSubfolders"];
        [host prepareWindow];
        [host.window.contentView layoutSubtreeIfNeeded];
        CheckWindow([NSURL fileURLWithPath:NSProcessInfo.processInfo.arguments.lastObject]);
        LPStopWatch();
        host = nil;
        fprintf(stderr, "Loupe window checks passed\n");
    }
    return 0;
}
