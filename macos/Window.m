#import "Window.h"

static NSButton *Arrow(NSString *name, NSString *symbol, NSString *label) {
    NSButton *button = [NSButton buttonWithImage:LPSymbol(symbol) target:host action:@selector(send:)];
    button.identifier = name;
    button.toolTip = label;
    [button setAccessibilityLabel:label];
    button.bordered = NO;
    button.contentTintColor = NSColor.whiteColor;
    button.wantsLayer = YES;
    button.layer.cornerRadius = 21;
    button.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.5].CGColor;
    button.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.17].CGColor;
    button.layer.borderWidth = 0.5;
    button.alphaValue = 0;
    return button;
}

@implementation LPPane
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layer.backgroundColor = [NSColor colorWithWhite:0.085 alpha:1].CGColor;
        self.canvas = [[LPCanvas alloc] initWithFrame:self.bounds];
        [self addSubview:_canvas];

        NSImageView *icon = [NSImageView imageViewWithImage:[LPSymbol(@"photo.on.rectangle.angled")
            imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:44 weight:NSFontWeightLight]]];
        icon.contentTintColor = NSColor.secondaryLabelColor;
        NSTextField *title = [NSTextField labelWithString:@"Drop photos or a folder here"];
        title.font = [NSFont systemFontOfSize:17 weight:NSFontWeightMedium];
        NSTextField *detail = [NSTextField wrappingLabelWithString:@"Open a photo to browse the rest of its folder."];
        detail.textColor = NSColor.secondaryLabelColor;
        detail.alignment = NSTextAlignmentCenter;
        NSButton *open = [NSButton buttonWithTitle:@"Open…" target:host action:@selector(send:)];
        open.identifier = @"openPanel";
        open.controlSize = NSControlSizeLarge;
        open.keyEquivalent = @"\r";
        NSButton *photos = [NSButton buttonWithTitle:@"Photos Library" target:host action:@selector(send:)];
        photos.identifier = @"photosAll";
        photos.controlSize = NSControlSizeLarge;
        NSStackView *buttons = [NSStackView stackViewWithViews:@[open, photos]];
        buttons.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        buttons.spacing = 10;
        NSStackView *stack = [NSStackView stackViewWithViews:@[icon, title, detail, buttons]];
        stack.orientation = NSUserInterfaceLayoutOrientationVertical;
        stack.alignment = NSLayoutAttributeCenterX;
        stack.spacing = 13;
        stack.edgeInsets = NSEdgeInsetsMake(40, 24, 40, 24);
        stack.wantsLayer = YES;
        stack.layer.cornerRadius = 20;
        stack.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.12].CGColor;
        stack.layer.borderWidth = 1;
        self.empty = stack;
        [self addSubview:stack];
        self.progress = [NSProgressIndicator new];
        _progress.style = NSProgressIndicatorStyleSpinning;
        _progress.displayedWhenStopped = NO;
        [_progress sizeToFit];
        [self addSubview:_progress];

        self.previous = Arrow(@"previous", @"chevron.left", @"Previous photo");
        self.next = Arrow(@"next", @"chevron.right", @"Next photo");
        [self addSubview:_previous];
        [self addSubview:_next];
        self.toast = [NSTextField labelWithString:@""];
        _toast.alignment = NSTextAlignmentCenter;
        _toast.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium];
        _toast.textColor = NSColor.whiteColor;
        NSView *capsule = [NSView new];
        capsule.wantsLayer = YES;
        capsule.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.72].CGColor;
        capsule.layer.cornerRadius = 15;
        capsule.alphaValue = 0;
        [capsule addSubview:_toast];
        [self addSubview:capsule];
    }
    return self;
}

- (void)layout {
    [super layout];
    NSRect b = self.bounds;
    _canvas.frame = b;
    _previous.frame = NSMakeRect(18, NSMidY(b) - 21, 42, 42);
    _next.frame = NSMakeRect(NSMaxX(b) - 60, NSMidY(b) - 21, 42, 42);
    NSSize size = _empty.fittingSize;
    size.width = MAX(0, MIN(b.size.width - 20, 400));
    _empty.frame = NSMakeRect(NSMidX(b) - size.width/2, NSMidY(b) - size.height/2, size.width, size.height);
    [_progress setFrameOrigin:NSMakePoint(NSMidX(b) - _progress.frame.size.width/2, NSMidY(b))];
    NSSize text = _toast.fittingSize;
    CGFloat width = text.width + 30;
    _toast.superview.frame = NSMakeRect(NSMidX(b) - width/2, 22, width, 30);
    _toast.frame = NSMakeRect(0, floor((30 - text.height)/2), width, text.height);
}
- (void)updateArrows:(NSInteger)index count:(NSInteger)count {
    _previous.hidden = index <= 0;
    _next.hidden = index + 1 >= count;
    _canvas.hidden = count == 0;
    _empty.hidden = count > 0;
}
@end

void LPToast(NSString *text) {
    LPPane *pane = host.pane;
    [pane.hideToast invalidate];
    pane.toast.stringValue = text;
    pane.needsLayout = YES;
    pane.toast.superview.alphaValue = 1;
    pane.hideToast = [NSTimer scheduledTimerWithTimeInterval:1.1 repeats:NO block:^(NSTimer *timer) {
        host.pane.toast.superview.animator.alphaValue = 0;
    }];
}
void loupe_toast(TEXT(text)) { LPToast(STRING(text)); }

void LPHover(BOOL inside) {
    LPPane *pane = host.pane;
    if (pane.arrowsVisible != inside) {
        pane.arrowsVisible = inside;
        pane.previous.animator.alphaValue = pane.next.animator.alphaValue = inside ? 1 : 0;
    }
    if (!inside) {
        [pane.hideArrows invalidate];
        pane.hideArrows = nil;
        return;
    }
    if (pane.hideArrows.valid) {
        pane.hideArrows.fireDate = [NSDate dateWithTimeIntervalSinceNow:1.8];
        return;
    }
    pane.hideArrows = [NSTimer scheduledTimerWithTimeInterval:1.8 repeats:NO block:^(NSTimer *timer) {
        NSPoint point = [host.pane convertPoint:host.window.mouseLocationOutsideOfEventStream fromView:nil];
        if (NSPointInRect(point, host.pane.previous.frame) || NSPointInRect(point, host.pane.next.frame)) return;
        LPHover(NO);
        if (host.pane.playing || (host.window.styleMask & NSWindowStyleMaskFullScreen))
            [NSCursor setHiddenUntilMouseMoves:YES];
    }];
}

void loupe_scanning(bool active) {
    BOOL show = active && !host.table.photoCount;
    host.pane.empty.hidden = show || host.table.photoCount;
    if (show) [host.pane.progress startAnimation:nil];
    else [host.pane.progress stopAnimation:nil];
}

static NSViewController *Controller(NSView *view) {
    NSViewController *controller = [NSViewController new];
    controller.view = view;
    return controller;
}

@implementation LPHost (Window)
- (void)buildWindow {
    self.images = [LPImages new];
    self.split = [NSSplitViewController new];
    self.split.splitView.vertical = YES;
    self.split.splitView.dividerStyle = NSSplitViewDividerStyleThin;
    NSView *side = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 156, 800)];
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(0, 28, 156, 772)];
    scroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    scroll.drawsBackground = NO;
    scroll.hasVerticalScroller = YES;
    scroll.autohidesScrollers = YES;
    self.table = [[LPSidebar alloc] initWithFrame:scroll.bounds];
    self.table.images = self.images;
    self.table.autoresizingMask = NSViewWidthSizable;
    scroll.documentView = self.table;
    [side addSubview:scroll];
    NSTextField *label = [NSTextField labelWithString:@""];
    label.frame = NSMakeRect(6, 6, 144, 16);
    label.autoresizingMask = NSViewWidthSizable;
    label.font = [NSFont systemFontOfSize:11];
    label.textColor = NSColor.secondaryLabelColor;
    label.alignment = NSTextAlignmentCenter;
    label.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [side addSubview:label];
    self.table.footer = label;
    self.sidebar = [NSSplitViewItem sidebarWithViewController:Controller(side)];
    self.sidebar.minimumThickness = 110;
    self.sidebar.maximumThickness = 300;
    self.sidebar.canCollapse = YES;
    [self.split addSplitViewItem:self.sidebar];

    self.pane = [[LPPane alloc] initWithFrame:NSMakeRect(0, 0, 1124, 800)];
    [self.split addSplitViewItem:[NSSplitViewItem splitViewItemWithViewController:Controller(self.pane)]];
    NSScrollView *infoScroll = [NSTextView scrollableTextView];
    self.info = infoScroll.documentView;
    self.info.textContainerInset = NSMakeSize(14, 18);
    self.info.editable = NO;
    self.info.selectable = YES;
    self.info.drawsBackground = NO;
    infoScroll.drawsBackground = NO;
    self.inspector = [NSSplitViewItem inspectorWithViewController:Controller(infoScroll)];
    self.inspector.minimumThickness = 240;
    self.inspector.maximumThickness = 380;
    self.inspector.canCollapse = YES;
    self.inspector.collapsed = YES;
    [self.split addSplitViewItem:self.inspector];

    self.window = [NSWindow windowWithContentViewController:self.split];
    self.window.title = @"Loupe";
    self.window.toolbarStyle = NSWindowToolbarStyleUnified;
    self.window.contentMinSize = NSMakeSize(640, 420);
    self.window.styleMask |= NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable;
    [self.window setContentSize:NSMakeSize(1280, 840)];
    self.window.delegate = self;
    self.window.releasedWhenClosed = NO;
    self.window.acceptsMouseMovedEvents = YES;
    [self.window registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    [self.window center];
    [self.split.splitView setPosition:156 ofDividerAtIndex:0];
    [self.pane updateArrows:0 count:0];
}
@end

void loupe_info(TEXT(label), TEXT(text)) {
    NSString *name = STRING(label), *value = STRING(text);
    NSTextStorage *storage = host.info.textStorage;
    if ([name isEqual:@"clear"]) {
        host.info.string = value;
        [host.info scrollRangeToVisible:NSMakeRange(0, 0)];
        return;
    }
    BOOL section = [name isEqual:@"section"], link = [name isEqual:@"maps"];
    if (!section && !link) {
        NSDictionary *attrs = @{NSFontAttributeName: [NSFont systemFontOfSize:11],
                                NSForegroundColorAttributeName: NSColor.secondaryLabelColor};
        [storage appendAttributedString:[[NSAttributedString alloc] initWithString:[name stringByAppendingString:@"\n"]
                                                                        attributes:attrs]];
    }
    NSMutableDictionary *attrs = [@{NSForegroundColorAttributeName: NSColor.labelColor,
        NSFontAttributeName: section ? [NSFont boldSystemFontOfSize:15] : [NSFont systemFontOfSize:13]} mutableCopy];
    if (link) { attrs[NSLinkAttributeName] = value; value = @"Show in Maps"; }
    [storage appendAttributedString:[[NSAttributedString alloc] initWithString:[value stringByAppendingString:@"\n\n"]
                                                                    attributes:attrs]];
}
