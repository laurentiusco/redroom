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

// Native macOS Dock progress bar drawn directly on NSApp.dockTile during long exports/compressions.
@interface LPDockProgressView : NSView
@property (nonatomic) double progress;
@end
@implementation LPDockProgressView
- (void)drawRect:(NSRect)dirtyRect {
    NSRect b = self.bounds;
    [NSApp.applicationIconImage drawInRect:b fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
    CGFloat w = b.size.width * 0.80, h = 14.0;
    CGFloat x = floor((b.size.width - w) * 0.5), y = 14.0;
    NSRect track = NSMakeRect(x, y, w, h);
    [[NSColor colorWithWhite:0.08 alpha:0.88] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:track xRadius:h / 2 yRadius:h / 2] fill];
    [[NSColor colorWithWhite:1 alpha:0.25] setStroke];
    NSBezierPath *border = [NSBezierPath bezierPathWithRoundedRect:NSInsetRect(track, 0.5, 0.5) xRadius:h / 2 yRadius:h / 2];
    border.lineWidth = 1.0;
    [border stroke];
    double p = MAX(0.0, MIN(1.0, _progress));
    CGFloat fw = MAX(h - 4.0, (w - 4.0) * p);
    NSRect fill = NSMakeRect(x + 2.0, y + 2.0, fw, h - 4.0);
    [[NSColor colorWithRed:1.0 green:0.28 blue:0.35 alpha:1.0] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:fill xRadius:(h - 4.0) / 2 yRadius:(h - 4.0) / 2] fill];
}
@end

void LPSetDockProgress(double fraction) {
    void (^apply)(void) = ^{
        NSDockTile *tile = NSApp.dockTile;
        if (fraction < 0.0) {
            if (tile.contentView) { tile.contentView = nil; [tile display]; }
            return;
        }
        LPDockProgressView *v = [tile.contentView isKindOfClass:LPDockProgressView.class]
            ? (LPDockProgressView *)tile.contentView
            : [[LPDockProgressView alloc] initWithFrame:NSMakeRect(0, 0, tile.size.width, tile.size.height)];
        v.progress = fraction;
        if (tile.contentView != v) tile.contentView = v;
        v.needsDisplay = YES;
        [tile display];
    };
    if (NSThread.isMainThread) apply();
    else dispatch_async(dispatch_get_main_queue(), apply);
}

void LPSetWindowCinemaChrome(NSWindow *window, BOOL visible) {
    if (!window) return;
    NSView *tb = [window standardWindowButton:NSWindowCloseButton].superview.superview;
    if (!tb || tb == window.contentView) return;
    CGFloat target = visible ? 1.0 : 0.0;
    if (fabs(tb.alphaValue - target) < 0.01) return;
    if (NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) {
        tb.alphaValue = target;
        return;
    }
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = visible ? 0.10 : 0.18;
        tb.animator.alphaValue = target;
    } completionHandler:nil];
}

// Draggable frosted export result chip (drop directly into Discord, Slack, Mail, or Finder).
LP_DIRECT_MEMBERS
@interface LPExportChipView : NSVisualEffectView <NSDraggingSource>
@property (nonatomic) NSURL *fileURL;
@property (nonatomic, copy) void (^onDismiss)(void);
- (void)configureURL:(NSURL *)url summary:(NSString *)summary;
@end

@implementation LPExportChipView {
    NSImageView *_icon;
    NSTextField *_label;
    NSTextField *_dragHint;
    NSButton *_copyBtn;
    NSButton *_revealBtn;
    NSButton *_closeBtn;
    NSPoint _downPt;
    BOOL _hovering;
    NSTimer *_autoHide;
}
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.material = NSVisualEffectMaterialHUDWindow;
        self.blendingMode = NSVisualEffectBlendingModeWithinWindow;
        self.state = NSVisualEffectStateActive;
        self.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        self.wantsLayer = YES;
        self.layer.cornerRadius = 16;
        self.layer.masksToBounds = YES;
        self.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.20].CGColor;
        self.layer.borderWidth = 1.0;

        _icon = [NSImageView new];
        _icon.imageScaling = NSImageScaleProportionallyUpOrDown;
        [self addSubview:_icon];

        _label = [NSTextField labelWithString:LPS("")];
        _label.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
        _label.textColor = NSColor.whiteColor;
        _label.lineBreakMode = NSLineBreakByTruncatingMiddle;
        [self addSubview:_label];

        _dragHint = [NSTextField labelWithString:LPS("Drag")];
        _dragHint.font = [NSFont systemFontOfSize:10.5 weight:NSFontWeightSemibold];
        _dragHint.textColor = [NSColor colorWithWhite:1 alpha:0.55];
        [self addSubview:_dragHint];

        NSButton *(^mkBtn)(const char *, const char *, SEL) = ^NSButton *(const char *sym, const char *tip, SEL sel) {
            NSButton *b = [NSButton buttonWithImage:LPSymbol(LPS(sym)) target:self action:sel];
            b.bordered = NO;
            b.refusesFirstResponder = YES;
            b.contentTintColor = [NSColor colorWithWhite:1 alpha:0.86];
            b.toolTip = LPS(tip);
            [self addSubview:b];
            return b;
        };
        _copyBtn = mkBtn("doc.on.doc", "Copy file to clipboard", @selector(copyFile:));
        _revealBtn = mkBtn("folder", "Show in Finder", @selector(revealFile:));
        _closeBtn = mkBtn("xmark.circle.fill", "Dismiss", @selector(hitClose:));
        _closeBtn.contentTintColor = NSColor.secondaryLabelColor;

        [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
            options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
              owner:self userInfo:nil]];
    }
    return self;
}
- (void)dealloc { [_autoHide invalidate]; }
- (void)scheduleAutoHide {
    [_autoHide invalidate];
    _autoHide = nil;
    if (_hovering) return;
    __weak LPExportChipView *ws = self;
    _autoHide = [NSTimer scheduledTimerWithTimeInterval:9.0 repeats:NO block:^(NSTimer *t) {
        LPExportChipView *s = ws;
        if (s && !s->_hovering && s.onDismiss) s.onDismiss();
    }];
}
- (void)configureURL:(NSURL *)url summary:(NSString *)summary {
    _fileURL = url;
    _icon.image = url ? [NSWorkspace.sharedWorkspace iconForFile:url.path] : LPSymbol(LPS("doc.fill"));
    _label.stringValue = summary ?: url.lastPathComponent ?: LPS("");
    [self scheduleAutoHide];
    self.needsLayout = YES;
}
- (NSSize)preferredSizeForMaxWidth:(CGFloat)maxW {
    CGFloat lw = MIN(MAX(140.0, maxW - 160.0), _label.fittingSize.width + 6.0);
    return NSMakeSize(MIN(maxW, lw + 150.0), 38.0);
}
- (void)layout {
    [super layout];
    NSRect b = self.bounds;
    _icon.frame = NSMakeRect(10, 9, 20, 20);
    CGFloat rx = b.size.width - 10;
    rx -= 20; _closeBtn.frame = NSMakeRect(rx, 9, 20, 20); rx -= 6;
    rx -= 22; _revealBtn.frame = NSMakeRect(rx, 8, 22, 22); rx -= 4;
    rx -= 22; _copyBtn.frame = NSMakeRect(rx, 8, 22, 22); rx -= 8;
    CGFloat dw = _dragHint.fittingSize.width + 2;
    rx -= dw; _dragHint.frame = NSMakeRect(rx, 11, dw, 14); rx -= 8;
    _label.frame = NSMakeRect(36, 10, MAX(40, rx - 36), 17);
}
- (void)mouseEntered:(NSEvent *)e { _hovering = YES; [_autoHide invalidate]; _autoHide = nil; }
- (void)mouseExited:(NSEvent *)e  { _hovering = NO; [self scheduleAutoHide]; }
- (void)mouseDown:(NSEvent *)e {
    _downPt = [self convertPoint:e.locationInWindow fromView:nil];
}
- (void)mouseDragged:(NSEvent *)e {
    if (!_fileURL) return;
    NSPoint pt = [self convertPoint:e.locationInWindow fromView:nil];
    if (hypot(pt.x - _downPt.x, pt.y - _downPt.y) < 4.0) return;
    NSDraggingItem *item = [[NSDraggingItem alloc] initWithPasteboardWriter:_fileURL];
    NSImage *dragImg = [NSWorkspace.sharedWorkspace iconForFile:_fileURL.path];
    dragImg.size = NSMakeSize(48, 48);
    [item setDraggingFrame:NSMakeRect(pt.x - 24, pt.y - 24, 48, 48) contents:dragImg];
    [self beginDraggingSessionWithItems:@[item] event:e source:self];
}
- (NSDragOperation)draggingSession:(NSDraggingSession *)s sourceOperationMaskForDraggingContext:(NSDraggingContext)ctx {
    return NSDragOperationCopy;
}
- (void)copyFile:(id)s {
    if (!_fileURL) return;
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    [pb clearContents];
    [pb writeObjects:@[_fileURL]];
    LPHaptic(NSHapticFeedbackPatternGeneric);
    _dragHint.stringValue = LPS("Copied");
    self.needsLayout = YES;
}
- (void)revealFile:(id)s {
    if (_fileURL) [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[_fileURL]];
}
- (void)hitClose:(id)s {
    [_autoHide invalidate];
    if (self.onDismiss) self.onDismiss();
}
@end

// Context-aware frosted macOS keyboard shortcut sheet (toggled with ?).
LP_DIRECT_MEMBERS
@interface LPShortcutSheetView : NSView
@property (nonatomic, copy) void (^onDismiss)(void);
- (void)populateForMode:(NSInteger)mode; // 0=Photo, 1=Video, 2=Audio, 3=Compare, 4=Grid
@end

@implementation LPShortcutSheetView {
    NSVisualEffectView *_card;
    NSTextField *_titleLbl;
    NSStackView *_cols;
    NSTextField *_footerLbl;
}
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.35].CGColor;
        _card = [[NSVisualEffectView alloc] initWithFrame:NSZeroRect];
        _card.material = NSVisualEffectMaterialHUDWindow;
        _card.blendingMode = NSVisualEffectBlendingModeWithinWindow;
        _card.state = NSVisualEffectStateActive;
        _card.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        _card.wantsLayer = YES;
        _card.layer.cornerRadius = 18;
        _card.layer.masksToBounds = YES;
        _card.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.18].CGColor;
        _card.layer.borderWidth = 1.0;

        _titleLbl = [NSTextField labelWithString:LPS("")];
        _titleLbl.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
        _titleLbl.textColor = NSColor.whiteColor;
        [_card addSubview:_titleLbl];

        _cols = [NSStackView new];
        _cols.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        _cols.alignment = NSLayoutAttributeTop;
        _cols.distribution = NSStackViewDistributionFillEqually;
        _cols.spacing = 24;
        [_card addSubview:_cols];

        _footerLbl = [NSTextField labelWithString:LPS("Press ? or Esc to close")];
        _footerLbl.font = [NSFont systemFontOfSize:11 weight:NSFontWeightRegular];
        _footerLbl.textColor = [NSColor colorWithWhite:1 alpha:0.5];
        _footerLbl.alignment = NSTextAlignmentCenter;
        [_card addSubview:_footerLbl];

        [self addSubview:_card];
    }
    return self;
}
- (void)populateForMode:(NSInteger)mode {
    for (NSView *v in [_cols.arrangedSubviews copy]) { [_cols removeArrangedSubview:v]; [v removeFromSuperview]; }
    static const char *const kTitles[5] = {
        "Photo Shortcuts", "Video Shortcuts", "Audio Shortcuts", "Side-by-Side Shortcuts", "Grid Shortcuts"
    };
    _titleLbl.stringValue = LPS(kTitles[MIN(4, MAX(0, mode))]);

    static const char *const kPhotoRows[] = {
        "← / → / ↑ / ↓|Previous / Next photo",
        "G|Grid contact sheet",
        "⌘F|Filter folder & subfolders",
        "⌘= / ⌘− / ⌘0 / ⌘1|Zoom in / out / Fit / 100%",
        "⇧⌘L|Lock zoom across burst shots",
        "⌘I / H|Info inspector / Exposure HUD",
        "⌘L / ⌘R|Lossless rotate left / right",
        "C|Interactive crop",
        "⌥⌘E / ⇧⌥⌘E|Convert / Compress to size",
        "⇧⌘C|Pick color (eyedropper)",
        "⇧C / ⇧⌘N|Compare / Open in new window",
        "P / B / F|Slideshow / Background / Full screen",
        NULL
    };
    static const char *const kVideoRows[] = {
        "Space / K|Play / Pause (hold click for 2×)",
        "← / →  ·  J / L|Seek ±5s  ·  ±10s",
        "0 – 9|Jump to 0% – 90%",
        ", / .|Step frame backward / forward",
        "[ / ]|Playback speed down / up",
        "⌥↑ / ⌥↓ / M|Volume (200% boost) / Mute",
        "↑ / ↓ / ⌘← / ⌘→|Previous / Next file in folder",
        "⇧⌘S|Search subtitles online",
        "⇧, / ⇧.|Subtitle sync −0.25s / +0.25s",
        "⌘[ / ⌘]|Previous / Next chapter",
        "⌘T / A / V|Trim / A–B loop / Aspect ratio",
        "⌃⌘P / F / ⌘2|PiP / Full screen / Fit window",
        NULL
    };
    static const char *const kAudioRows[] = {
        "Space / K|Play / Pause",
        "← / →  ·  J / L|Seek ±5s  ·  ±10s",
        "↑ / ↓ / ⌘← / ⌘→|Previous / Next track",
        "0 – 9|Jump to 0% – 90%",
        "[ / ]|Playback speed down / up",
        "⌥↑ / ⌥↓ / M|Volume (200% boost) / Mute",
        "A|Set A–B loop",
        "⌃⌘S / ⌘I|Sidebar / Info inspector",
        NULL
    };
    static const char *const kCompareRows[] = {
        "Space|Play / Pause all videos",
        "S|Sync all videos to first pane",
        "M|Mute / Unmute all panes",
        "Drag divider|Resize split panes (snaps at 50%)",
        "Double-click divider|Reset equal split",
        "Right-click pane|Close / Keep only / Pop out",
        "⌘= / ⌘− / ⌘0|Zoom all panes",
        "Esc|Exit side-by-side view",
        NULL
    };
    static const char *const kGridRows[] = {
        "Arrows|Move selection",
        "Return|Open selected item",
        "⌘= / ⌘−|Larger / Smaller thumbnails",
        "⌘-click / ⇧-click|Multi-select for bulk actions",
        "⌘A|Select all items",
        "⇧C|Compare or watch selected",
        "⌘F|Filter items",
        "G / Esc|Exit grid view",
        NULL
    };
    const char *const *rows = (mode == 1) ? kVideoRows : (mode == 2 ? kAudioRows : (mode == 3 ? kCompareRows : (mode == 4 ? kGridRows : kPhotoRows)));
    NSInteger count = 0;
    while (rows[count]) count++;
    NSInteger half = (count + 1) / 2;

    for (NSInteger colIdx = 0; colIdx < 2; colIdx++) {
        NSStackView *col = [NSStackView new];
        col.orientation = NSUserInterfaceLayoutOrientationVertical;
        col.alignment = NSLayoutAttributeLeading;
        col.spacing = 8;
        NSInteger start = colIdx == 0 ? 0 : half;
        NSInteger end = colIdx == 0 ? half : count;
        for (NSInteger i = start; i < end; i++) {
            const char *sep = strchr(rows[i], '|');
            if (!sep) continue;
            NSString *kStr = [[NSString alloc] initWithBytes:rows[i] length:(size_t)(sep - rows[i]) encoding:NSUTF8StringEncoding];
            NSString *dStr = LPS(sep + 1);
            NSView *row = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 260, 22)];
            [row.heightAnchor constraintEqualToConstant:22].active = YES;
            NSTextField *kLbl = [NSTextField labelWithString:kStr];
            kLbl.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightSemibold];
            kLbl.textColor = [NSColor colorWithWhite:1 alpha:0.92];
            kLbl.wantsLayer = YES;
            kLbl.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:0.12].CGColor;
            kLbl.layer.cornerRadius = 5;
            kLbl.alignment = NSTextAlignmentCenter;
            kLbl.translatesAutoresizingMaskIntoConstraints = NO;
            NSTextField *dLbl = [NSTextField labelWithString:dStr];
            dLbl.font = [NSFont systemFontOfSize:12 weight:NSFontWeightRegular];
            dLbl.textColor = [NSColor colorWithWhite:1 alpha:0.78];
            dLbl.lineBreakMode = NSLineBreakByTruncatingTail;
            dLbl.translatesAutoresizingMaskIntoConstraints = NO;
            [row addSubview:kLbl];
            [row addSubview:dLbl];
            [NSLayoutConstraint activateConstraints:@[
                [kLbl.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
                [kLbl.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
                [kLbl.widthAnchor constraintGreaterThanOrEqualToConstant:58],
                [dLbl.leadingAnchor constraintEqualToAnchor:kLbl.trailingAnchor constant:10],
                [dLbl.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor],
                [dLbl.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            ]];
            [col addArrangedSubview:row];
        }
        [_cols addArrangedSubview:col];
    }
    self.needsLayout = YES;
}
- (void)layout {
    [super layout];
    NSRect b = self.bounds;
    CGFloat cw = MIN(620, MAX(440, b.size.width - 48));
    NSInteger rowsPerCol = _cols.arrangedSubviews.count ? (NSInteger)[(NSStackView *)_cols.arrangedSubviews[0] arrangedSubviews].count : 4;
    CGFloat ch = MIN(b.size.height - 60, 88.0 + rowsPerCol * 30.0);
    _card.frame = NSMakeRect(floor(NSMidX(b) - cw / 2), floor(NSMidY(b) - ch / 2), cw, ch);
    _titleLbl.frame = NSMakeRect(22, ch - 40, cw - 44, 22);
    _cols.frame = NSMakeRect(22, 34, cw - 44, MAX(40, ch - 82));
    _footerLbl.frame = NSMakeRect(22, 10, cw - 44, 16);
}
- (void)mouseDown:(NSEvent *)e {
    NSPoint pt = [self convertPoint:e.locationInWindow fromView:nil];
    if (!NSPointInRect(pt, _card.frame) && self.onDismiss) self.onDismiss();
}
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
    NSView *_toastSwatch;
    LPExportChipView *_exportChip;
    LPShortcutSheetView *_shortcutSheet;
    NSButton *_liveTextBtn;
    BOOL _exportChipOpen;
    BOOL _shortcutSheetOpen;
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

        // Centered floating toast (with optional circular color swatch for eyedropper)
        self.toast = [NSTextField labelWithString:@""];
        _toast.alignment = NSTextAlignmentCenter;
        _toast.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium];
        _toast.textColor = NSColor.whiteColor;
        _toastSwatch = [NSView new];
        _toastSwatch.wantsLayer = YES;
        _toastSwatch.layer.cornerRadius = 7;
        _toastSwatch.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.55].CGColor;
        _toastSwatch.layer.borderWidth = 1.0;
        _toastSwatch.hidden = YES;
        LPPassThroughView *capsule = [LPPassThroughView new];
        capsule.wantsLayer = YES;
        capsule.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.78].CGColor;
        capsule.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.14].CGColor;
        capsule.layer.borderWidth = 0.5;
        capsule.layer.cornerRadius = 15;
        capsule.alphaValue = 0;
        [capsule addSubview:_toastSwatch];
        [capsule addSubview:_toast];
        [self addSubview:capsule];

        // Subtle Apple Photos-style Live Text badge (bottom-right, visible when text detected on photo)
        _liveTextBtn = [NSButton buttonWithImage:LPSymbol(LPS("text.viewfinder")) target:self action:@selector(hitLiveTextBtn:)];
        _liveTextBtn.bordered = NO;
        _liveTextBtn.refusesFirstResponder = YES;
        _liveTextBtn.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:14 weight:NSFontWeightMedium];
        _liveTextBtn.contentTintColor = NSColor.whiteColor;
        _liveTextBtn.wantsLayer = YES;
        _liveTextBtn.layer.backgroundColor = [NSColor colorWithWhite:0.08 alpha:0.72].CGColor;
        _liveTextBtn.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.20].CGColor;
        _liveTextBtn.layer.borderWidth = 0.5;
        _liveTextBtn.layer.cornerRadius = 15;
        _liveTextBtn.toolTip = LPS("Live Text — drag to select text or click to highlight");
        _liveTextBtn.hidden = YES;
        [self addSubview:_liveTextBtn];

        // Draggable export result chip (bottom-center, shown after Compress / Convert / Remux / Trim)
        _exportChip = [[LPExportChipView alloc] initWithFrame:NSZeroRect];
        _exportChip.hidden = YES;
        _exportChip.onDismiss = ^{ [weakPane dismissExportChip]; };
        [self addSubview:_exportChip];

        // Context-aware keyboard shortcut sheet (toggled with ?)
        _shortcutSheet = [[LPShortcutSheetView alloc] initWithFrame:self.bounds];
        _shortcutSheet.hidden = YES;
        _shortcutSheet.onDismiss = ^{ [weakPane dismissShortcutSheet]; };
        [self addSubview:_shortcutSheet];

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

- (void)hitLiveTextBtn:(id)sender { [_canvas toggleLiveTextHighlight]; }

- (void)setLiveTextBadgeAvailable:(BOOL)available active:(BOOL)active {
    BOOL show = available && !_gridVisible && !_cropVisible && !_compareVisible && !_canvas.videoHost.playingVideo;
    _liveTextBtn.hidden = !show;
    _liveTextBtn.contentTintColor = active ? NSColor.controlAccentColor : NSColor.whiteColor;
    _liveTextBtn.layer.borderColor = active ? NSColor.controlAccentColor.CGColor : [NSColor colorWithWhite:1 alpha:0.20].CGColor;
    self.needsLayout = YES;
}

- (BOOL)exportChipVisible { return _exportChipOpen; }

- (void)showExportChipForURL:(NSURL *)fileURL summary:(NSString *)summary {
    if (!fileURL) return;
    [_hideToast invalidate];
    _hideToast = nil;
    _toast.superview.alphaValue = 0;
    [_exportChip configureURL:fileURL summary:summary];
    _exportChipOpen = YES;
    _exportChip.hidden = NO;
    _exportChip.alphaValue = 0.0;
    self.needsLayout = YES;
    [self layoutSubtreeIfNeeded];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.16;
        self->_exportChip.animator.alphaValue = 1.0;
    } completionHandler:nil];
}

- (void)dismissExportChip {
    if (!_exportChipOpen) return;
    _exportChipOpen = NO;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.14;
        self->_exportChip.animator.alphaValue = 0.0;
    } completionHandler:^{
        if (!self->_exportChipOpen) self->_exportChip.hidden = YES;
    }];
}

- (BOOL)shortcutSheetVisible { return _shortcutSheetOpen; }

- (void)toggleShortcutSheet {
    if (_shortcutSheetOpen) { [self dismissShortcutSheet]; return; }
    NSInteger mode = 0;
    if (_gridVisible) mode = 4;
    else if (_compareVisible) mode = 3;
    else if (_canvas.videoHost.playingVideo) mode = _canvas.videoHost.isAudioOnly ? 2 : 1;
    [_shortcutSheet populateForMode:mode];
    _shortcutSheetOpen = YES;
    _shortcutSheet.hidden = NO;
    _shortcutSheet.alphaValue = 0.0;
    self.needsLayout = YES;
    [self layoutSubtreeIfNeeded];
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.12;
        self->_shortcutSheet.animator.alphaValue = 1.0;
    } completionHandler:nil];
}

- (void)dismissShortcutSheet {
    if (!_shortcutSheetOpen) return;
    _shortcutSheetOpen = NO;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.10;
        self->_shortcutSheet.animator.alphaValue = 0.0;
    } completionHandler:^{
        if (!self->_shortcutSheetOpen) self->_shortcutSheet.hidden = YES;
    }];
}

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

    CGFloat topInset = self.safeAreaInsets.top;
    NSSize text = _toast.fittingSize;
    BOOL hasSwatch = !_toastSwatch.hidden;
    CGFloat width = text.width + (hasSwatch ? 48.0 : 30.0);
    CGFloat toastY = !_exportChip.hidden ? 66 : (_bulkBar.hidden ? 22 : 64);
    _toast.superview.frame = NSMakeRect(floor(NSMidX(b) - width/2), toastY, width, 30);
    if (hasSwatch) {
        _toastSwatch.frame = NSMakeRect(10, 8, 14, 14);
        _toast.frame = NSMakeRect(28, floor((30 - text.height)/2), text.width + 6, text.height);
    } else {
        _toast.frame = NSMakeRect(0, floor((30 - text.height)/2), width, text.height);
    }

    if (!_liveTextBtn.hidden) {
        _liveTextBtn.frame = NSMakeRect(NSMaxX(b) - 46, 16, 30, 30);
    }

    if (!_exportChip.hidden) {
        NSSize cs = [_exportChip preferredSizeForMaxWidth:MAX(240, b.size.width - 40)];
        CGFloat cy = _bulkBar.hidden ? 18 : 58;
        _exportChip.frame = NSMakeRect(floor(NSMidX(b) - cs.width / 2), cy, cs.width, cs.height);
    }

    if (!_shortcutSheet.hidden) {
        _shortcutSheet.frame = b;
    }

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
        _liveBadge.frame = NSMakeRect(16, NSMaxY(b) - topInset - 38, ls.width + 16, 22);
    }
    if (!_hudPill.hidden) {
        NSSize hs = _hud.fittingSize;
        CGFloat hw = MIN(b.size.width - 32, hs.width + 22);
        _hudPill.frame = NSMakeRect(16, 16, hw, 26);
        _hud.frame = NSMakeRect(11, floor((26 - hs.height)/2), hw - 22, hs.height);
    }
    if (!_searchBar.hidden) {
        CGFloat bw = MIN(340, MAX(220, b.size.width - 40));
        _searchBar.frame = NSMakeRect(floor(NSMidX(b) - bw/2), NSMaxY(b) - topInset - 46, bw, 32);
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

void LPToastColor(NSColor *color, NSString *text) {
    LPPane *pane = host.pane;
    [pane.hideToast invalidate];
    pane.toast.stringValue = text;
    NSView *sw = pane.toast.superview.subviews.firstObject;
    if (sw && sw != pane.toast) {
        sw.hidden = (color == nil);
        if (color) sw.layer.backgroundColor = color.CGColor;
    }
    pane.needsLayout = YES;
    pane.toast.superview.alphaValue = 1;
    __weak LPPane *weakPane = pane;
    pane.hideToast = [NSTimer scheduledTimerWithTimeInterval:(color ? 2.2 : 1.1) repeats:NO block:^(NSTimer *timer) {
        weakPane.toast.superview.animator.alphaValue = 0;
    }];
}
void LPToast(NSString *text) { LPToastColor(nil, text); }
void redroom_toast(TEXT(text)) { LPToast(STRING(text)); }

void LPShowExportResultChip(LPHost *target, NSURL *fileURL, NSString *summary) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!target || !fileURL) return;
        [target.pane showExportChipForURL:fileURL summary:summary];
        if (!NSApp.isActive) [NSApp requestUserAttention:NSInformationalRequest];
    });
}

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
    self.window.title = LPS("Redroom");
    self.window.toolbarStyle = NSWindowToolbarStyleUnified;
    self.window.titlebarAppearsTransparent = YES;
    self.window.contentMinSize = NSMakeSize(640, 420);
    self.window.styleMask |= NSWindowStyleMaskResizable | NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskFullSizeContentView;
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
