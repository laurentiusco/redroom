#import "Window.h"

NSImage *LPSymbol(NSString *symbol) {
    static NSMutableDictionary<NSString *, NSImage *> *cache;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ cache = [NSMutableDictionary dictionaryWithCapacity:16]; });
    NSImage *img = cache[symbol];
    if (!img) {
        img = [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
        if (img) cache[symbol] = img;
    }
    return img;
}

static NSMenuItem *Command(NSString *title, NSString *command, NSString *shortcut) {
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
    if (!native) item.target = host;
    return item;
}

void loupe_menu(TEXT(parent), TEXT(name), TEXT(label), TEXT(key)) {
    NSString *group = STRING(parent), *command = STRING(name), *title = STRING(label);
    NSMenu *menu = host.menus[group];
    if (!command.length) { [menu addItem:NSMenuItem.separatorItem]; return; }
    if ([command hasPrefix:@">"]) {
        NSString *identifier = [command substringFromIndex:1];
        NSMenu *sub = [[NSMenu alloc] initWithTitle:title];
        host.menus[identifier] = sub;
        NSMenuItem *item = [menu addItemWithTitle:title action:NULL keyEquivalent:@""];
        item.submenu = sub;
        if ([identifier isEqual:@"services"]) NSApp.servicesMenu = sub;
        if ([identifier isEqual:@"window"]) NSApp.windowsMenu = sub;
        if ([identifier isEqual:@"photos"]) sub.delegate = host;
        return;
    }
    NSMenuItem *item = Command(title, command, STRING(key));
    [menu addItem:item];
    if (![group isEqual:@"zoom"] && ![group isEqual:@"recent"]) host.commands[command] = item;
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
- (void)menuNeedsUpdate:(NSMenu *)menu {
    if (menu == self.menus[@"photos"]) LPPhotoPopulateMenu(menu);
}
@end

void LPZoomLabel(NSString *text) { host.buttons[@"zoom"].title = text; }

void loupe_controls(TEXT(undo), bool playing, bool recursive, TEXT(sort), int64_t seconds, bool info) {
    NSDictionary<NSString *, NSMenuItem *> *commands = host.commands;
    commands[@"undo"].title = undoLength ? STRING(undo) : @"Undo";
    commands[@"undo"].enabled = undoLength != 0;
    commands[@"recursive"].state = recursive;
    commands[@"info"].title = info ? @"Hide Info" : @"Show Info";
    if (host.inspector.collapsed == info) host.inspector.collapsed = !info;
    NSString *sortStr = STRING(sort);
    for (NSMenuItem *item in host.menus[@"sort"].itemArray) item.state = [item.identifier isEqual:sortStr];
    NSString *duration = [NSString stringWithFormat:@"time%lld", seconds];
    for (NSMenuItem *item in host.menus[@"duration"].itemArray) item.state = [item.identifier isEqual:duration];
    NSUInteger count = host.table.photoCount;
    BOOL hasPhoto = count > 0;
    for (NSString *command in @[@"zoomIn", @"zoomOut", @"zoom", @"share"])
        host.buttons[command].enabled = hasPhoto;
    host.pane.playing = playing;
    commands[@"play"].title = playing ? @"Pause Slideshow" : @"Play Slideshow";
    NSButton *button = host.buttons[@"play"];
    button.enabled = count > 1;
    button.image = LPSymbol(playing ? @"pause.fill" : @"play.fill");
    button.toolTip = commands[@"play"].title;
    [button setAccessibilityLabel:button.toolTip];
}

static void AddItem(NSMenu *menu, NSString *path, NSString *title, NSString *name, NSString *symbol) {
    NSMenuItem *item = Command(title, name, @"");
    item.image = LPSymbol(symbol);
    item.representedObject = path;
    [menu addItem:item];
}

NSMenu *LPContextMenu(NSString *path) {
    if (!path.length) return nil;
    BOOL isPhotos = LPIsPhotoURI(path);
    NSMenu *menu = [NSMenu new];
    AddItem(menu, path, @"Copy", @"copy", @"doc.on.doc");
    if (!isPhotos) {
        AddItem(menu, path, @"Show in Finder", @"reveal", @"folder");
        NSMenuItem *open = [menu addItemWithTitle:@"Open With" action:NULL keyEquivalent:@""];
        open.image = LPSymbol(@"arrow.up.forward.app");
        NSMenu *apps = [NSMenu new];
        open.submenu = apps;
        NSURL *url = [NSURL fileURLWithPath:path];
        for (NSURL *app in [NSWorkspace.sharedWorkspace URLsForApplicationsToOpenURL:url]) {
            if ([app isEqual:NSBundle.mainBundle.bundleURL]) continue;
            NSMenuItem *item = Command(app.lastPathComponent.stringByDeletingPathExtension, @"openWith", @"");
            item.representedObject = @[url, app];
            item.image = [NSWorkspace.sharedWorkspace iconForFile:app.path];
            item.image.size = NSMakeSize(16, 16);
            [apps addItem:item];
        }
        [menu addItem:NSMenuItem.separatorItem];
        AddItem(menu, path, @"Rotate Left", @"left", @"rotate.left");
        AddItem(menu, path, @"Rotate Right", @"right", @"rotate.right");
    }
    [menu addItem:NSMenuItem.separatorItem];
    AddItem(menu, path, isPhotos ? @"Delete from Photos" : @"Move to Trash", @"trash", @"trash");
    return menu;
}

void loupe_action(TEXT(action), TEXT(file)) {
    NSString *command = STRING(action), *path = STRING(file);
    BOOL isPhotos = LPIsPhotoURI(path);
    NSURL *url = (path.length && !isPhotos) ? [NSURL fileURLWithPath:path] : nil;
    if ([command isEqual:@"clearRecentMenu"]) [host.menus[@"recent"] removeAllItems];
    else if ([command isEqual:@"openPanel"]) {
        NSOpenPanel *panel = NSOpenPanel.openPanel;
        panel.canChooseFiles = panel.canChooseDirectories = panel.allowsMultipleSelection = YES;
        panel.allowedContentTypes = @[UTTypeImage];
        [panel beginSheetModalForWindow:host.window completionHandler:^(NSModalResponse response) {
            if (response == NSModalResponseOK) LPOpen(panel.URLs);
        }];
    } else if ([command isEqual:@"sidebar"]) [host.split toggleSidebar:nil];
    else if ([command isEqual:@"fullscreen"] ||
             ([command isEqual:@"exitFullscreen"] && (host.window.styleMask & NSWindowStyleMaskFullScreen)))
        [host.window toggleFullScreen:nil];
    else if ([command isEqual:@"reveal"] && url) [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[url]];
    else if ([command isEqual:@"copy"]) {
        if (isPhotos) { LPPhotoCopy(path); return; }
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        [pb clearContents];
        [pb writeObjects:@[url]];
        NSData *tiff = [host.images cached:path full:YES].image.TIFFRepresentation;
        if (tiff) [pb setData:tiff forType:NSPasteboardTypeTIFF];
        LPToast(@"Copied");
    } else if ([command isEqual:@"share"]) {
        NSButton *button = host.buttons[@"share"];
        if (isPhotos) { LPPhotoShare(path, button); return; }
        NSSharingServicePicker *picker = [[NSSharingServicePicker alloc] initWithItems:@[url]];
        [picker showRelativeToRect:button.bounds ofView:button preferredEdge:NSRectEdgeMinY];
    } else if ([command isEqual:@"deletePhoto"] && isPhotos) {
        LPPhotoDelete(path);
    } else if ([command hasPrefix:@"zoom"] || [command isEqual:@"fit"] || command.integerValue > 0) {
        [host.pane.canvas adjust:command.integerValue ? @"percent" : command amount:command.integerValue event:nil];
        if ([command isEqual:@"fit"]) LPToast(@"Fit");
    }
}
