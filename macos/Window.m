#import "Window.h"

static CGColorRef CheckerColor(void) {
    static CGColorRef cached;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSImage *tile = [NSImage imageWithSize:NSMakeSize(24, 24) flipped:NO drawingHandler:^BOOL(NSRect rect) {
            [[NSColor colorWithWhite:0.17 alpha:1] setFill];
            NSRectFill(rect);
            [[NSColor colorWithWhite:0.23 alpha:1] setFill];
            NSRectFill(NSMakeRect(0, 0, 12, 12));
            NSRectFill(NSMakeRect(12, 12, 12, 12));
            return YES;
        }];
        cached = CGColorRetain([NSColor colorWithPatternImage:tile].CGColor);
    });
    return cached;
}

@interface LPPassThroughView : NSView
@end
@implementation LPPassThroughView
- (NSView *)hitTest:(NSPoint)point { return nil; }
@end

@implementation LPHistogramView {
    NSData *_bins;
}
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layer.cornerRadius = 8;
        self.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.28].CGColor;
        self.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.08].CGColor;
        self.layer.borderWidth = 1;
    }
    return self;
}
- (void)updateWithBins:(NSData *)bins {
    _bins = bins;
    self.needsDisplay = YES;
}
- (void)drawRect:(NSRect)dirtyRect {
    if (!_bins || _bins.length < 4 * 256 * sizeof(uint32_t)) return;
    const uint32_t *raw = (const uint32_t *)_bins.bytes;
    uint32_t peak = 1;
    for (int ch = 0; ch < 3; ch++) {
        for (int i = 2; i < 254; i++) {
            uint32_t v = raw[ch * 256 + i];
            if (v > peak) peak = v;
        }
    }
    NSRect b = NSInsetRect(self.bounds, 6, 6);
    if (b.size.width <= 0 || b.size.height <= 0) return;

    NSColor *fills[4] = {
        [NSColor colorWithRed:1.0 green:0.28 blue:0.26 alpha:0.38],
        [NSColor colorWithRed:0.24 green:0.86 blue:0.42 alpha:0.38],
        [NSColor colorWithRed:0.26 green:0.56 blue:1.0 alpha:0.38],
        [NSColor colorWithWhite:1.0 alpha:0.24],
    };
    CGFloat maxLog = log1p((double)peak);
    for (int ch = 0; ch < 4; ch++) {
        NSBezierPath *path = [NSBezierPath bezierPath];
        [path moveToPoint:NSMakePoint(b.origin.x, b.origin.y)];
        for (int i = 0; i < 256; i++) {
            uint32_t v = raw[ch * 256 + i];
            if (i > 0 && i < 255) v = (raw[ch * 256 + i - 1] + v * 2 + raw[ch * 256 + i + 1]) >> 2;
            CGFloat norm = maxLog > 0 ? MIN(1.0, log1p((double)v) / maxLog) : 0;
            CGFloat x = b.origin.x + (CGFloat)i / 255.0 * b.size.width;
            CGFloat y = b.origin.y + norm * b.size.height;
            [path lineToPoint:NSMakePoint(x, y)];
        }
        [path lineToPoint:NSMakePoint(NSMaxX(b), b.origin.y)];
        [path closePath];
        [fills[ch] setFill];
        [path fill];
        if (ch == 3) {
            [[NSColor colorWithWhite:1 alpha:0.48] setStroke];
            path.lineWidth = 1;
            [path stroke];
        }
    }
}
@end

static NSButton *Arrow(LPHost *owner, NSString *name, NSString *symbol, NSString *label) {
    NSButton *button = [NSButton buttonWithImage:LPSymbol(symbol) target:owner action:@selector(send:)];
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

LP_DIRECT_MEMBERS
@interface LPPane ()
- (instancetype)initWithFrame:(NSRect)frame owner:(LPHost *)owner;
@end

@implementation LPPane {
    NSButton *_clearSearch;
    NSImageView *_searchIcon;
    NSButton *_bulkCompare, *_bulkConvert, *_bulkCompress, *_bulkRotate, *_bulkRename, *_bulkTrash, *_bulkClear;
}
- (instancetype)initWithFrame:(NSRect)frame owner:(LPHost *)owner {
    if ((self = [super initWithFrame:frame])) {
        self.owner = owner;
        self.wantsLayer = YES;
        self.backgroundMode = @"dark";
        self.layer.backgroundColor = [NSColor colorWithWhite:0.085 alpha:1].CGColor;

        self.canvas = [[LPCanvas alloc] initWithFrame:self.bounds];
        [self addSubview:_canvas];

        self.grid = [[LPGridView alloc] initWithFrame:self.bounds];
        _grid.owner = owner;
        _grid.images = owner.images;
        _grid.hidden = YES;
        [self addSubview:_grid];

        self.compareView = [[LPCompareView alloc] initWithFrame:self.bounds];
        _compareView.owner = owner;
        _compareView.hidden = YES;
        [self addSubview:_compareView];

        self.cropOverlay = [[LPCropView alloc] initWithFrame:self.bounds];
        _cropOverlay.owner = owner;
        _cropOverlay.hidden = YES;
        __weak LPPane *weakPane = self;
        _cropOverlay.onFinish = ^(BOOL changed) { [weakPane endCrop]; };
        [self addSubview:_cropOverlay];

        NSImageView *icon = [NSImageView imageViewWithImage:[LPSymbol(@"photo.on.rectangle.angled")
            imageWithSymbolConfiguration:[NSImageSymbolConfiguration configurationWithPointSize:44 weight:NSFontWeightLight]]];
        icon.contentTintColor = NSColor.secondaryLabelColor;
        NSTextField *title = [NSTextField labelWithString:@"Drop photos or a folder here"];
        title.font = [NSFont systemFontOfSize:17 weight:NSFontWeightMedium];
        NSTextField *detail = [NSTextField wrappingLabelWithString:@"Open a photo to browse the rest of its folder."];
        detail.textColor = NSColor.secondaryLabelColor;
        detail.alignment = NSTextAlignmentCenter;
        NSButton *open = [NSButton buttonWithTitle:@"Open…" target:owner action:@selector(send:)];
        open.identifier = @"openPanel";
        open.controlSize = NSControlSizeLarge;
        open.keyEquivalent = @"\r";
        open.toolTip = LPS("Open files or a folder (⌘O)");
        NSButton *photos = [NSButton buttonWithTitle:@"Photos Library" target:owner action:@selector(send:)];
        photos.identifier = @"photosAll";
        photos.controlSize = NSControlSizeLarge;
        photos.toolTip = LPS("Browse your Apple Photos library (⇧⌘P)");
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

        self.previous = Arrow(owner, @"previous", @"chevron.left", LPS("Previous item (← / ↑)"));
        self.next = Arrow(owner, @"next", @"chevron.right", LPS("Next item (→ / ↓)"));
        [self addSubview:_previous];
        [self addSubview:_next];

        // Live Photo badge (top-left, shown only for Apple Photos Live Photos)
        NSButton *live = [NSButton buttonWithTitle:@" LIVE" image:LPSymbol(@"livephoto") target:self action:@selector(toggleLive:)];
        live.imagePosition = NSImageLeading;
        live.bordered = NO;
        live.font = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
        live.contentTintColor = NSColor.whiteColor;
        live.wantsLayer = YES;
        live.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.62].CGColor;
        live.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.18].CGColor;
        live.layer.borderWidth = 0.5;
        live.layer.cornerRadius = 11;
        live.toolTip = @"Play Live Photo";
        live.hidden = YES;
        self.liveBadge = live;
        [self addSubview:live];

        // Click-through minimal Exposure HUD (bottom-left)
        LPPassThroughView *hudPill = [LPPassThroughView new];
        hudPill.wantsLayer = YES;
        hudPill.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.66].CGColor;
        hudPill.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.12].CGColor;
        hudPill.layer.borderWidth = 0.5;
        hudPill.layer.cornerRadius = 8;
        hudPill.hidden = YES;
        NSTextField *hud = [NSTextField labelWithString:@""];
        hud.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightMedium];
        hud.textColor = [NSColor colorWithWhite:1 alpha:0.92];
        hud.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [hudPill addSubview:hud];
        self.hud = hud;
        self.hudPill = hudPill;
        [self addSubview:hudPill];

        // Centered floating toast
        self.toast = [NSTextField labelWithString:@""];
        _toast.alignment = NSTextAlignmentCenter;
        _toast.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium];
        _toast.textColor = NSColor.whiteColor;
        LPPassThroughView *capsule = [LPPassThroughView new];
        capsule.wantsLayer = YES;
        capsule.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.72].CGColor;
        capsule.layer.cornerRadius = 15;
        capsule.alphaValue = 0;
        [capsule addSubview:_toast];
        [self addSubview:capsule];

        // Floating inline search pill (top-center, shown on ⌘F)
        NSView *bar = [NSView new];
        bar.wantsLayer = YES;
        bar.layer.backgroundColor = [NSColor colorWithWhite:0.12 alpha:0.94].CGColor;
        bar.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.16].CGColor;
        bar.layer.borderWidth = 1;
        bar.layer.cornerRadius = 16;
        bar.hidden = YES;
        _searchIcon = [NSImageView imageViewWithImage:LPSymbol(@"magnifyingglass")];
        _searchIcon.contentTintColor = NSColor.secondaryLabelColor;
        [bar addSubview:_searchIcon];
        NSTextField *field = [NSTextField new];
        field.bordered = NO;
        field.drawsBackground = NO;
        field.focusRingType = NSFocusRingTypeNone;
        field.font = [NSFont systemFontOfSize:13];
        field.textColor = NSColor.whiteColor;
        field.placeholderString = @"Filter photos…";
        field.delegate = (id)self;
        [bar addSubview:field];
        NSTextField *cnt = [NSTextField labelWithString:@""];
        cnt.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightMedium];
        cnt.textColor = NSColor.secondaryLabelColor;
        cnt.alignment = NSTextAlignmentRight;
        [bar addSubview:cnt];
        _clearSearch = [NSButton buttonWithImage:LPSymbol(@"xmark.circle.fill") target:self action:@selector(dismissSearch:)];
        _clearSearch.bordered = NO;
        _clearSearch.contentTintColor = NSColor.secondaryLabelColor;
        _clearSearch.toolTip = @"Clear filter (Esc)";
        [bar addSubview:_clearSearch];
        self.searchField = field;
        self.searchCount = cnt;
        self.searchBar = bar;
        [self addSubview:bar];

        // Floating bulk action bar (bottom-center, visible when 2+ items selected)
        NSView *bulk = [NSView new];
        bulk.wantsLayer = YES;
        bulk.layer.backgroundColor = [NSColor colorWithWhite:0.12 alpha:0.95].CGColor;
        bulk.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.18].CGColor;
        bulk.layer.borderWidth = 1;
        bulk.layer.cornerRadius = 17;
        bulk.hidden = YES;

        NSTextField *blbl = [NSTextField labelWithString:@""];
        blbl.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightSemibold];
        blbl.textColor = NSColor.whiteColor;
        [bulk addSubview:blbl];
        self.bulkLabel = blbl;

        NSButton *(^makeBulkBtn)(NSString *, NSString *, NSString *, const char *) = ^NSButton *(NSString *title, NSString *cmd, NSString *sym, const char *tip) {
            NSButton *b = title.length
                ? [NSButton buttonWithTitle:title image:LPSymbol(sym) target:owner action:@selector(send:)]
                : [NSButton buttonWithImage:LPSymbol(sym) target:owner action:@selector(send:)];
            b.imagePosition = title.length ? NSImageLeading : NSImageOnly;
            b.bordered = NO;
            b.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
            b.contentTintColor = NSColor.whiteColor;
            b.identifier = cmd;
            b.toolTip = LPS(tip);
            [b setAccessibilityLabel:b.toolTip];
            [bulk addSubview:b];
            return b;
        };
        _bulkCompare  = makeBulkBtn(@" Compare", @"compare", @"rectangle.split.2x1", "Compare or watch side by side (⇧C)");
        _bulkConvert  = makeBulkBtn(@" Convert…", @"convert", @"arrow.triangle.2.circlepath", "Convert or resize selected items (⌥⌘E)");
        _bulkCompress = makeBulkBtn(@" Compress…", @"compress", @"doc.zipper", "Compress selected items to target size (⇧⌥⌘E)");
        _bulkRotate   = makeBulkBtn(@" Rotate", @"right", @"rotate.right", "Rotate selected images 90° clockwise (⌘R)");
        _bulkRename  = makeBulkBtn(@" Rename…", @"rename", @"pencil", "Batch rename selected files (⇧⌘E)");
        _bulkTrash   = makeBulkBtn(@" Trash", @"trash", @"trash", "Move selected items to Trash (⌘⌫)");
        _bulkTrash.contentTintColor = NSColor.systemRedColor;
        _bulkClear   = [NSButton buttonWithImage:LPSymbol(@"xmark.circle.fill") target:self action:@selector(clearBulk:)];
        _bulkClear.bordered = NO;
        _bulkClear.contentTintColor = NSColor.secondaryLabelColor;
        _bulkClear.toolTip = @"Clear selection (Esc)";
        [bulk addSubview:_bulkClear];
        self.bulkBar = bulk;
        [self addSubview:bulk];
    }
    return self;
}

- (void)clearBulk:(id)sender { [_owner clearMultiSelection]; }

- (void)updateBulkBar:(NSArray<NSString *> *)paths {
    BOOL show = paths.count > 1 && !_cropVisible && !_compareVisible;
    _bulkBar.hidden = !show;
    if (!show) return;
    _bulkLabel.stringValue = [NSString stringWithFormat:@"%lu selected", (unsigned long)paths.count];
    NSUInteger imgs = 0, vids = 0, rot = 0, modDisk = 0, delAny = 0;
    for (NSString *p in paths) {
        if (LPIsVideoPath(p)) vids++;
        else if (!LPIsAudioPath(p)) imgs++;
        if (LPCanRotatePath(p)) rot++;
        if (LPCanModifyDiskFile(p)) { modDisk++; delAny++; }
        else if (LPIsPhotoURI(p) && LPPhotoCanDelete(p)) delAny++;
    }
    _bulkCompare.hidden = !((imgs + vids) >= 2 && (imgs + vids) <= 4);
    _bulkCompare.title = (imgs == 0 && vids >= 2) ? @"Watch Side by Side" : @"Compare";
    _bulkConvert.hidden = (imgs == 0);
    _bulkCompress.hidden = (imgs + vids == 0);
    _bulkRotate.hidden = (rot == 0);
    _bulkRename.hidden = (modDisk < 2);
    _bulkTrash.hidden = (delAny == 0);
    self.needsLayout = YES;
}

- (void)beginCrop:(NSString *)path {
    if (!LPCanCropPath(path)) return;
    [self endCompare];
    [_canvas stopMedia];
    _cropVisible = YES;
    _cropOverlay.hidden = NO;
    [_cropOverlay beginForPath:path image:_canvas.photo.image];
    _previous.hidden = YES;
    _next.hidden = YES;
    _hudPill.hidden = YES;
    _bulkBar.hidden = YES;
    [self.window makeFirstResponder:_cropOverlay];
    self.needsLayout = YES;
}

- (void)endCrop {
    if (!_cropVisible) return;
    _cropVisible = NO;
    _cropOverlay.hidden = YES;
    [self updateArrows:_grid.selectedIndex >= 0 ? _grid.selectedIndex : 0 count:_owner.table.photoCount];
    [self setHudText:_hud.stringValue];
    [self updateBulkBar:_owner.selectedIndices.count > 1 ? [_owner selectedPaths] : nil];
    [self.window makeFirstResponder:nil];
}

- (void)beginCompare:(NSArray<NSString *> *)paths {
    NSMutableArray<NSString *> *items = [NSMutableArray array];
    for (NSString *p in paths) if (!LPIsAudioPath(p) && !LPIsStreamURL(p)) [items addObject:p];
    if (items.count < 2) { LPToastC("Select 2 to 4 photos or videos to compare"); return; }
    [self endCrop];
    [_canvas stopMedia];
    _compareVisible = YES;
    _compareView.hidden = NO;
    _bulkBar.hidden = YES;
    _previous.hidden = YES;
    _next.hidden = YES;
    _hudPill.hidden = YES;
    [_compareView showPaths:items images:_owner.images];
    self.needsLayout = YES;
}

- (void)endCompare {
    if (!_compareVisible) return;
    _compareVisible = NO;
    [_compareView closeCompare];
    _compareView.hidden = YES;
    [self updateArrows:_grid.selectedIndex >= 0 ? _grid.selectedIndex : 0 count:_owner.table.photoCount];
    [self setHudText:_hud.stringValue];
    [self updateBulkBar:_owner.selectedIndices.count > 1 ? [_owner selectedPaths] : nil];
}

- (void)toggleLive:(id)sender { [_canvas playLivePhoto:YES]; }

- (void)dismissSearch:(id)sender {
    _searchField.stringValue = @"";
    [self setSearchMode:NO];
    [_owner dispatch:@"filter" value:@"" number:0];
}

- (void)setSearchMode:(BOOL)visible {
    _searchVisible = visible;
    _searchBar.hidden = !visible;
    self.needsLayout = YES;
    if (visible) [self.window makeFirstResponder:_searchField];
    else [self.window makeFirstResponder:nil];
}

- (void)controlTextDidChange:(NSNotification *)note {
    [_owner dispatch:@"filter" value:_searchField.stringValue number:0];
}

- (BOOL)control:(NSControl *)control textView:(NSTextView *)textView doCommandBySelector:(SEL)sel {
    if (sel == @selector(cancelOperation:)) {
        [self dismissSearch:nil];
        return YES;
    }
    if (sel == @selector(insertNewline:)) {
        [self.window makeFirstResponder:nil];
        return YES;
    }
    return NO;
}

- (void)setGridMode:(BOOL)enabled {
    _gridVisible = enabled;
    _grid.hidden = !enabled;
    _canvas.hidden = enabled || _owner.table.photoCount == 0;
    if (enabled) {
        [_canvas stopMedia];
        _previous.hidden = YES;
        _next.hidden = YES;
        _liveBadge.hidden = YES;
        _hudPill.hidden = YES;
        [_grid selectPhoto:_grid.selectedIndex >= 0 ? (NSUInteger)_grid.selectedIndex : 0];
    } else {
        [self updateArrows:_grid.selectedIndex >= 0 ? _grid.selectedIndex : 0 count:_owner.table.photoCount];
        [self setHudText:_hud.stringValue];
    }
}

- (void)setHudText:(NSString *)text {
    _hud.stringValue = text ?: @"";
    _hudPill.hidden = !_hudVisible || _gridVisible || !_hud.stringValue.length || _owner.table.photoCount == 0;
    self.needsLayout = YES;
}

- (void)updateLiveBadge:(BOOL)isLive {
    _liveBadge.hidden = !isLive || _gridVisible;
    self.needsLayout = YES;
}

- (void)applyBackground:(NSString *)mode {
    _backgroundMode = mode ?: @"dark";
    if ([_backgroundMode isEqual:@"black"]) self.layer.backgroundColor = NSColor.blackColor.CGColor;
    else if ([_backgroundMode isEqual:@"light"]) self.layer.backgroundColor = [NSColor colorWithWhite:0.925 alpha:1].CGColor;
    else if ([_backgroundMode isEqual:@"checker"]) self.layer.backgroundColor = CheckerColor();
    else self.layer.backgroundColor = [NSColor colorWithWhite:0.085 alpha:1].CGColor;
}

- (void)layout {
    [super layout];
    NSRect b = self.bounds;
    _canvas.frame = b;
    _grid.frame = b;
    _compareView.frame = b;
    _cropOverlay.frame = b;
    _previous.frame = NSMakeRect(18, NSMidY(b) - 21, 42, 42);
    _next.frame = NSMakeRect(NSMaxX(b) - 60, NSMidY(b) - 21, 42, 42);
    NSSize size = _empty.fittingSize;
    size.width = MAX(0, MIN(b.size.width - 20, 420));
    _empty.frame = NSMakeRect(NSMidX(b) - size.width/2, NSMidY(b) - size.height/2, size.width, size.height);
    [_progress setFrameOrigin:NSMakePoint(NSMidX(b) - _progress.frame.size.width/2, NSMidY(b))];

    NSSize text = _toast.fittingSize;
    CGFloat width = text.width + 30;
    CGFloat toastY = _bulkBar.hidden ? 22 : 64;
    _toast.superview.frame = NSMakeRect(NSMidX(b) - width/2, toastY, width, 30);
    _toast.frame = NSMakeRect(0, floor((30 - text.height)/2), width, text.height);

    if (!_bulkBar.hidden) {
        CGFloat x = 14;
        NSSize ls = _bulkLabel.fittingSize;
        _bulkLabel.frame = NSMakeRect(x, 9, ls.width + 4, 16);
        x += ls.width + 14;
        for (NSButton *btn in @[_bulkCompare, _bulkConvert, _bulkCompress, _bulkRotate, _bulkRename, _bulkTrash]) {
            if (btn.hidden) continue;
            NSSize bs = btn.fittingSize;
            btn.frame = NSMakeRect(x, 5, bs.width + 8, 24);
            x += bs.width + 12;
        }
        _bulkClear.frame = NSMakeRect(x, 7, 20, 20);
        CGFloat bw = x + 28;
        _bulkBar.frame = NSMakeRect(floor(NSMidX(b) - bw/2), 16, bw, 34);
    }

    if (!_liveBadge.hidden) {
        NSSize ls = _liveBadge.fittingSize;
        _liveBadge.frame = NSMakeRect(16, NSMaxY(b) - 38, ls.width + 16, 22);
    }
    if (!_hudPill.hidden) {
        NSSize hs = _hud.fittingSize;
        CGFloat hw = MIN(b.size.width - 32, hs.width + 22);
        _hudPill.frame = NSMakeRect(16, 16, hw, 26);
        _hud.frame = NSMakeRect(11, floor((26 - hs.height)/2), hw - 22, hs.height);
    }
    if (!_searchBar.hidden) {
        CGFloat bw = MIN(340, MAX(220, b.size.width - 40));
        _searchBar.frame = NSMakeRect(floor(NSMidX(b) - bw/2), NSMaxY(b) - 46, bw, 32);
        _searchIcon.frame = NSMakeRect(11, 8, 16, 16);
        NSSize cs = _searchCount.fittingSize;
        CGFloat cw = _searchCount.stringValue.length ? MIN(90, cs.width + 4) : 0;
        _clearSearch.frame = NSMakeRect(bw - 28, 6, 20, 20);
        _searchCount.frame = NSMakeRect(bw - 32 - cw, 8, cw, 16);
        _searchField.frame = NSMakeRect(32, 6, MAX(40, bw - 68 - cw), 20);
    }
}

- (void)updateArrows:(NSInteger)index count:(NSInteger)count {
    _previous.hidden = _gridVisible || index <= 0;
    _next.hidden = _gridVisible || index + 1 >= count;
    _canvas.hidden = _gridVisible || count == 0;
    _empty.hidden = count > 0 || _searchVisible;
}
@end

void LPToast(NSString *text) {
    LPPane *pane = host.pane;
    [pane.hideToast invalidate];
    pane.toast.stringValue = text;
    pane.needsLayout = YES;
    pane.toast.superview.alphaValue = 1;
    __weak LPPane *weakPane = pane;
    pane.hideToast = [NSTimer scheduledTimerWithTimeInterval:1.1 repeats:NO block:^(NSTimer *timer) {
        weakPane.toast.superview.animator.alphaValue = 0;
    }];
}
void redroom_toast(TEXT(text)) { LPToast(STRING(text)); }

void LPHover(BOOL inside) {
    LPHost *target = host;
    LPPane *pane = target.pane;
    if (pane.gridVisible) return;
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
    __weak LPHost *weakTarget = target;
    pane.hideArrows = [NSTimer scheduledTimerWithTimeInterval:1.8 repeats:NO block:^(NSTimer *timer) {
        LPHost *t = weakTarget;
        if (!t) return;
        NSPoint point = [t.pane convertPoint:t.window.mouseLocationOutsideOfEventStream fromView:nil];
        if (NSPointInRect(point, t.pane.previous.frame) || NSPointInRect(point, t.pane.next.frame)) return;
        LPRunOnHost(t, ^BOOL { LPHover(NO); return YES; });
        if (t.pane.playing || (t.window.styleMask & NSWindowStyleMaskFullScreen))
            [NSCursor setHiddenUntilMouseMoves:YES];
    }];
}

void redroom_scanning(bool active) {
    BOOL show = active && !host.table.photoCount;
    host.pane.empty.hidden = show || host.table.photoCount || host.pane.searchVisible;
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
    self.table.owner = self;
    self.table.images = self.images;
    self.table.autoresizingMask = NSViewWidthSizable;
    scroll.documentView = self.table;
    [side addSubview:scroll];
    NSTextField *label = [NSTextField labelWithString:@""];
    label.frame = NSMakeRect(6, 6, 144, 16);
    label.autoresizingMask = NSViewWidthSizable;
    label.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    label.textColor = NSColor.secondaryLabelColor;
    label.alignment = NSTextAlignmentCenter;
    label.lineBreakMode = NSLineBreakByTruncatingMiddle;
    [side addSubview:label];
    self.table.footer = label;
    self.sidebar = [NSSplitViewItem sidebarWithViewController:Controller(side)];
    self.sidebar.minimumThickness = 110;
    self.sidebar.maximumThickness = 300;
    self.sidebar.canCollapse = YES;
    self.sidebar.collapsed = [NSUserDefaults.standardUserDefaults boolForKey:@"sidebarCollapsed"];
    [self.split addSplitViewItem:self.sidebar];

    self.pane = [[LPPane alloc] initWithFrame:NSMakeRect(0, 0, 1124, 800) owner:self];
    [self.split addSplitViewItem:[NSSplitViewItem splitViewItemWithViewController:Controller(self.pane)]];

    // Inspector pane: fixed-height live RGB+Luma histogram pinned above scrollable EXIF metadata
    NSView *inspBox = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 260, 800)];
    LPHistogramView *hist = [[LPHistogramView alloc] initWithFrame:NSMakeRect(14, 712, 232, 74)];
    hist.autoresizingMask = NSViewWidthSizable | NSViewMinYMargin;
    [inspBox addSubview:hist];
    self.histogram = hist;
    NSScrollView *infoScroll = [NSTextView scrollableTextView];
    infoScroll.frame = NSMakeRect(0, 0, 260, 704);
    infoScroll.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.info = infoScroll.documentView;
    self.info.textContainerInset = NSMakeSize(14, 10);
    self.info.editable = NO;
    self.info.selectable = YES;
    self.info.drawsBackground = NO;
    infoScroll.drawsBackground = NO;
    [inspBox addSubview:infoScroll];
    self.inspector = [NSSplitViewItem inspectorWithViewController:Controller(inspBox)];
    self.inspector.minimumThickness = 240;
    self.inspector.maximumThickness = 380;
    self.inspector.canCollapse = YES;
    self.inspector.collapsed = YES;
    [self.split addSplitViewItem:self.inspector];

    self.window = [NSWindow windowWithContentViewController:self.split];
    self.window.title = @"Redroom";
    self.window.toolbarStyle = NSWindowToolbarStyleUnified;
    self.window.contentMinSize = NSMakeSize(640, 420);
    self.window.styleMask |= NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable;
    [self.window setContentSize:NSMakeSize(1280, 840)];
    self.window.delegate = (id)self;
    self.window.releasedWhenClosed = NO;
    self.window.acceptsMouseMovedEvents = YES;
    [self.window registerForDraggedTypes:@[NSPasteboardTypeFileURL]];
    [self.window center];
    [self.split.splitView setPosition:156 ofDividerAtIndex:0];
    [self.pane updateArrows:0 count:0];
}
@end

void redroom_info(TEXT(label), TEXT(text)) {
    NSString *name = STRING(label), *value = STRING(text);
    if ([name isEqual:@"hud"]) {
        [host.pane setHudText:value];
        return;
    }
    NSTextStorage *storage = host.info.textStorage;
    if ([name isEqual:@"clear"]) {
        host.info.string = value;
        [host.info scrollRangeToVisible:NSMakeRange(0, 0)];
        if (value.length) [host.histogram updateWithBins:nil];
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
