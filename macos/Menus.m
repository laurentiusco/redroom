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

void loupe_menu(TEXT(parent), TEXT(name), TEXT(label), TEXT(key)) {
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

void loupe_tool(TEXT(name), TEXT(label), TEXT(symbol)) {
    NSString *command = STRING(name);
    if ([command isEqual:@"space"]) { [host.order addObject:NSToolbarFlexibleSpaceItemIdentifier]; return; }
    [host.order addObject:command];
    NSButton *button;
    if ([command isEqual:@"zoom"]) {
        button = [NSButton buttonWithTitle:@"Fit" target:host action:@selector(send:)];
        button.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
        [button.widthAnchor constraintEqualToConstant:58].active = YES;
    } else {
        button = [NSButton buttonWithImage:LPSymbol(STRING(symbol)) target:host action:@selector(send:)];
        [button.widthAnchor constraintEqualToConstant:30].active = YES;
    }
    button.bordered = NO;
    button.identifier = command;
    button.toolTip = STRING(label);
    [button setAccessibilityLabel:button.toolTip];
    host.buttons[command] = button;
}

@implementation LPHost (Menus)
- (void)attachToolbar {
    NSToolbar *toolbar = [[NSToolbar alloc] initWithIdentifier:@"LoupeToolbar"];
    toolbar.delegate = self;
    toolbar.displayMode = NSToolbarDisplayModeIconOnly;
    self.window.toolbar = toolbar;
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
    return item;
}
@end

void LPZoomLabel(NSString *text) { host.buttons[@"zoom"].title = text; }

void loupe_controls(TEXT(undo), uint64_t flags, TEXT(sort), int64_t seconds, TEXT(bg)) {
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
    BOOL hasPhoto = count > 0;
    for (NSString *command in @[@"zoomIn", @"zoomOut", @"zoom", @"share", @"grid"])
        host.buttons[command].enabled = hasPhoto;
    host.buttons[@"grid"].image = LPSymbol(grid ? @"rectangle" : @"square.grid.2x2");
    host.buttons[@"grid"].toolTip = grid ? @"Single Photo View (G)" : @"Grid View (G)";
    host.pane.playing = playing;
    NSButton *playBtn = host.buttons[@"play"];
    playBtn.enabled = count > 1;
    playBtn.image = LPSymbol(playing ? @"pause.fill" : @"play.fill");
    playBtn.toolTip = playing ? @"Pause Slideshow" : @"Play Slideshow";
    [playBtn setAccessibilityLabel:playBtn.toolTip];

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

static void AddItem(NSMenu *menu, LPHost *target, NSString *path, NSString *title, NSString *name, NSString *symbol) {
    NSMenuItem *item = Command(title, name, @"", target);
    item.image = LPSymbol(symbol);
    item.representedObject = path;
    [menu addItem:item];
}

NSMenu *LPContextMenu(NSString *path) {
    if (!path.length) return nil;
    LPHost *target = host;
    BOOL isPhotos = LPIsPhotoURI(path);
    BOOL isVideo = LPIsVideoPath(path);
    NSMenu *menu = [NSMenu new];
    AddItem(menu, target, path, @"Copy", @"copy", @"doc.on.doc");
    if (isPhotos) {
        BOOL fav = LPPhotoIsFavorite(path);
        AddItem(menu, target, path, fav ? @"Unfavorite" : @"Favorite", @"favorite", fav ? @"heart.slash" : @"heart");
    } else {
        AddItem(menu, target, path, @"Show in Finder", @"reveal", @"folder");
        NSMenuItem *open = [menu addItemWithTitle:@"Open With" action:NULL keyEquivalent:@""];
        open.image = LPSymbol(@"arrow.up.forward.app");
        NSMenu *apps = [NSMenu new];
        open.submenu = apps;
        NSURL *url = [NSURL fileURLWithPath:path];
        for (NSURL *app in [NSWorkspace.sharedWorkspace URLsForApplicationsToOpenURL:url]) {
            if ([app isEqual:NSBundle.mainBundle.bundleURL]) continue;
            NSMenuItem *item = Command(app.lastPathComponent.stringByDeletingPathExtension, @"openWith", @"", target);
            item.representedObject = @[url, app];
            item.image = [NSWorkspace.sharedWorkspace iconForFile:app.path];
            item.image.size = NSMakeSize(16, 16);
            [apps addItem:item];
        }
        [menu addItem:NSMenuItem.separatorItem];
        if (!isVideo) {
            AddItem(menu, target, path, @"Rotate Left", @"left", @"rotate.left");
            AddItem(menu, target, path, @"Rotate Right", @"right", @"rotate.right");
        }
        AddItem(menu, target, path, @"Rename…", @"rename", @"pencil");
        AddItem(menu, target, path, @"Copy to Folder…", @"copyTo", @"folder.badge.plus");
        AddItem(menu, target, path, @"Move to Folder…", @"moveTo", @"folder.badge.gearshape");
    }
    [menu addItem:NSMenuItem.separatorItem];
    AddItem(menu, target, path, isPhotos ? @"Delete from Photos" : @"Move to Trash", @"trash", @"trash");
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

static NSURL *UniqueDestURL(NSURL *dir, NSString *filename) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *candidate = [dir URLByAppendingPathComponent:filename];
    if (![fm fileExistsAtPath:candidate.path]) return candidate;
    NSString *stem = filename.stringByDeletingPathExtension;
    NSString *ext = filename.pathExtension;
    for (int n = 2; n < 1000; n++) {
        NSString *alt = ext.length ? [NSString stringWithFormat:@"%@ %d.%@", stem, n, ext] :
                                     [NSString stringWithFormat:@"%@ %d", stem, n];
        candidate = [dir URLByAppendingPathComponent:alt];
        if (![fm fileExistsAtPath:candidate.path]) return candidate;
    }
    return candidate;
}

static void TransferToFolder(LPHost *target, NSString *path, BOOL move) {
    NSOpenPanel *panel = NSOpenPanel.openPanel;
    panel.canChooseFiles = NO;
    panel.canChooseDirectories = YES;
    panel.canCreateDirectories = YES;
    panel.allowsMultipleSelection = NO;
    panel.prompt = move ? @"Move Here" : @"Copy Here";
    NSString *lastDir = [NSUserDefaults.standardUserDefaults stringForKey:@"lastExportFolder"];
    if (lastDir.length && [NSFileManager.defaultManager fileExistsAtPath:lastDir])
        panel.directoryURL = [NSURL fileURLWithPath:lastDir];
    [panel beginSheetModalForWindow:target.window completionHandler:^(NSModalResponse resp) {
        if (resp != NSModalResponseOK || !panel.URL) return;
        [NSUserDefaults.standardUserDefaults setObject:panel.URL.path forKey:@"lastExportFolder"];
        NSURL *src = [NSURL fileURLWithPath:path];
        NSURL *dst = UniqueDestURL(panel.URL, path.lastPathComponent);
        NSFileManager *fm = NSFileManager.defaultManager;
        BOOL ok = move ? [fm moveItemAtURL:src toURL:dst error:nil] : [fm copyItemAtURL:src toURL:dst error:nil];
        LPRunOnHost(target, ^BOOL {
            if (ok) {
                LPToast([NSString stringWithFormat:@"%@ to %@", move ? @"Moved" : @"Copied", panel.URL.lastPathComponent]);
                if (move) [target dispatch:@"changed" value:@"" number:0];
            } else {
                LPToast(move ? @"Couldn’t move file" : @"Couldn’t copy file");
            }
            return YES;
        });
    }];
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

void loupe_action(TEXT(action), TEXT(file)) {
    LPHost *target = host;
    NSString *command = STRING(action), *path = STRING(file);
    BOOL isPhotos = LPIsPhotoURI(path);
    NSURL *url = (path.length && !isPhotos) ? [NSURL fileURLWithPath:path] : nil;

    if ([command isEqual:@"clearRecentMenu"]) [appDelegate.menus[@"recent"] removeAllItems];
    else if ([command isEqual:@"newWindow"]) {
        uint64_t h = loupe_new_viewer();
        if (h) [appDelegate spawnWindowWithHandle:h ownsHandle:YES cascade:YES];
    } else if ([command isEqual:@"openPanel"]) {
        NSOpenPanel *panel = NSOpenPanel.openPanel;
        panel.canChooseFiles = panel.canChooseDirectories = panel.allowsMultipleSelection = YES;
        panel.allowedContentTypes = @[UTTypeImage, UTTypeMovie];
        [panel beginSheetModalForWindow:target.window completionHandler:^(NSModalResponse response) {
            if (response == NSModalResponseOK) [target openURLs:panel.URLs];
        }];
    } else if ([command isEqual:@"sidebar"]) {
        [target.split toggleSidebar:nil];
        [NSUserDefaults.standardUserDefaults setBool:target.sidebar.collapsed forKey:@"sidebarCollapsed"];
    } else if ([command isEqual:@"grid"]) {
        BOOL on = [path isEqual:@"1"];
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
    else if ([command isEqual:@"copy"]) {
        if (isPhotos) { LPPhotoCopy(path); return; }
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        [pb clearContents];
        [pb writeObjects:@[url]];
        NSData *tiff = [target.images cached:path full:YES].image.TIFFRepresentation;
        if (tiff) [pb setData:tiff forType:NSPasteboardTypeTIFF];
        LPToast(@"Copied");
    } else if ([command isEqual:@"share"]) {
        NSButton *button = target.buttons[@"share"];
        if (isPhotos) { LPPhotoShare(path, button); return; }
        NSSharingServicePicker *picker = [[NSSharingServicePicker alloc] initWithItems:@[url]];
        [picker showRelativeToRect:button.bounds ofView:button preferredEdge:NSRectEdgeMinY];
    } else if ([command isEqual:@"deletePhoto"] && isPhotos) {
        LPPhotoDelete(path);
    } else if ([command isEqual:@"favorite"] && isPhotos) {
        LPPhotoToggleFavorite(path);
    } else if ([command isEqual:@"rename"] && !isPhotos) {
        PromptRename(target, path);
    } else if ([command isEqual:@"copyTo"] && !isPhotos) {
        TransferToFolder(target, path, NO);
    } else if ([command isEqual:@"moveTo"] && !isPhotos) {
        TransferToFolder(target, path, YES);
    } else if ([command isEqual:@"print"]) {
        PrintPhoto(target, path);
    } else if ([command hasPrefix:@"zoom"] || [command isEqual:@"fit"] || command.integerValue > 0) {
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
