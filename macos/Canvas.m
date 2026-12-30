#import "Host.h"

@interface LPCenteredClip : NSClipView
@end
@implementation LPCenteredClip
- (NSRect)constrainBoundsRect:(NSRect)proposed {
    NSRect r = [super constrainBoundsRect:proposed];
    NSRect frame = self.documentView.frame;
    if (r.size.width >= frame.size.width) r.origin.x = NSMidX(frame) - r.size.width / 2;
    if (r.size.height >= frame.size.height) r.origin.y = NSMidY(frame) - r.size.height / 2;
    return r;
}
@end

@interface LPDocument : NSImageView
@property (weak) LPCanvas *owner;
@property BOOL dragging;
@end

@implementation LPDocument
- (BOOL)acceptsFirstResponder { return NO; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)canPan {
    NSSize size = self.owner.contentSize;
    double m = self.owner.magnification;
    return self.frame.size.width * m > size.width + 0.5 || self.frame.size.height * m > size.height + 0.5;
}
- (void)mouseDown:(NSEvent *)event {
    if (event.clickCount == 2) [_owner adjust:@"toggle" amount:0 event:event];
    else if (self.canPan) { self.dragging = YES; [NSCursor.closedHandCursor push]; }
}
- (void)mouseDragged:(NSEvent *)event {
    if (!self.dragging) return;
    NSClipView *clip = _owner.contentView;
    NSRect r = clip.bounds;
    r.origin.x -= event.deltaX / _owner.magnification;
    r.origin.y += event.deltaY / _owner.magnification;
    [clip scrollToPoint:[clip constrainBoundsRect:r].origin];
    [_owner reflectScrolledClipView:clip];
}
- (void)mouseUp:(NSEvent *)event {
    if (self.dragging) { self.dragging = NO; [NSCursor pop]; }
}
- (void)resetCursorRects {
    if (self.canPan) [self addCursorRect:self.visibleRect cursor:NSCursor.openHandCursor];
}
- (NSMenu *)menuForEvent:(NSEvent *)event { return [_owner menuForEvent:event]; }
@end

@implementation LPCanvas {
    BOOL _fitted, _swiped;
    double _dx, _dy;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.contentView = [LPCenteredClip new];
        self.contentView.drawsBackground = NO;
        self.drawsBackground = NO;
        self.wantsLayer = YES;
        self.allowsMagnification = YES;
        self.minMagnification = 0.001;
        self.maxMagnification = 32;
        self.usesPredominantAxisScrolling = NO;
        LPDocument *doc = [LPDocument new];
        doc.owner = self;
        doc.animates = YES;
        doc.imageScaling = NSImageScaleAxesIndependently;
        doc.layerContentsRedrawPolicy = NSViewLayerContentsRedrawOnSetNeedsDisplay;
        self.documentView = doc;
        self.photo = doc;
        [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
            options:NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved |
                    NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect owner:self userInfo:nil]];
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(endZoom:)
            name:NSScrollViewDidEndLiveMagnifyNotification object:self];
    }
    return self;
}

- (void)show:(LPImage *)image path:(NSString *)path fade:(BOOL)fade {
    BOOL reset = ![_path isEqual:path] || !NSEqualSizes(_photo.frame.size, image.pixels);
    if (fade && reset && _photo.image) {
        CATransition *transition = [CATransition animation];
        transition.type = kCATransitionFade;
        transition.duration = 0.5;
        [self.layer addAnimation:transition forKey:@"slide"];
    }
    _path = path;
    _photo.image = image.image;
    if (!image) { LPZoomLabel(@"Fit"); return; }
    if (reset) {
        _photo.frame = (NSRect){NSZeroPoint, image.pixels};
        [self adjust:@"initial" amount:0 event:nil];
    }
}

- (void)adjust:(NSString *)action amount:(double)amount event:(NSEvent *)event {
    if (!_photo.image) return;
    NSSize size = self.contentSize, pixels = _photo.frame.size;
    LPLens lens = {size.width, size.height, pixels.width, pixels.height,
                   self.window.backingScaleFactor ?: 2, self.magnification, 0, 0, 0, _fitted};
    loupe_zoom(&lens, UTF8(action), amount);
    if (lens.minimum <= 0 || lens.target <= 0) return;
    _fitted = lens.fitted;
    self.minMagnification = lens.minimum;
    NSRect visible = self.contentView.bounds;
    NSPoint center = event ? [_photo convertPoint:event.locationInWindow fromView:nil] :
                             NSMakePoint(NSMidX(visible), NSMidY(visible));
    BOOL animate = [action isEqual:@"toggle"] || [action isEqual:@"percent"] ||
                   [action isEqual:@"fit"] || [action hasPrefix:@"zoom"];
    if (animate && !NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) {
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *context) {
            context.duration = 0.2;
            context.timingFunction = [CAMediaTimingFunction functionWithControlPoints:0.2 :0.9 :0.3 :1];
            context.allowsImplicitAnimation = YES;
            [self.animator setMagnification:lens.target centeredAtPoint:center];
        } completionHandler:^{ [self recenter]; }];
    } else {
        if (![action isEqual:@"live"] && self.magnification != lens.target)
            [self setMagnification:lens.target centeredAtPoint:center];
        [self recenter];
    }
    NSString *label = _fitted ? @"Fit" : [NSString stringWithFormat:@"%lld%%", lens.percent];
    LPZoomLabel(label);
    if (event || [action isEqual:@"percent"] || [action hasPrefix:@"zoom"]) LPToast(label);
}

- (void)recenter {
    if (_fitted) {
        [self.contentView scrollToPoint:[self.contentView constrainBoundsRect:self.contentView.bounds].origin];
        [self reflectScrolledClipView:self.contentView];
    }
    [self.window invalidateCursorRectsForView:_photo];
}
- (void)setFrameSize:(NSSize)size {
    BOOL changed = !NSEqualSizes(size, self.frame.size);
    [super setFrameSize:size];
    if (changed) [self adjust:@"reset" amount:0 event:nil];
}
- (void)viewDidChangeBackingProperties {
    [super viewDidChangeBackingProperties];
    [self adjust:@"reset" amount:0 event:nil];
}
- (void)magnifyWithEvent:(NSEvent *)event {
    [super magnifyWithEvent:event];
    [self adjust:@"live" amount:0 event:event];
}
- (void)endZoom:(NSNotification *)note { [self adjust:@"end" amount:0 event:nil]; }
- (void)smartMagnifyWithEvent:(NSEvent *)event { [self adjust:@"toggle" amount:0 event:event]; }
- (void)scrollWheel:(NSEvent *)event {
    if (!event.hasPreciseScrollingDeltas || (event.modifierFlags & NSEventModifierFlagCommand)) {
        if (event.momentumPhase || !event.scrollingDeltaY) return;
        double delta = event.scrollingDeltaY * (event.isDirectionInvertedFromDevice ? -1 : 1);
        [self adjust:event.hasPreciseScrollingDeltas ? @"scroll" : @"wheel" amount:delta event:event];
    } else if (_fitted && ![(LPDocument *)_photo canPan]) {
        if (event.phase == NSEventPhaseBegan) { _swiped = NO; _dx = _dy = 0; }
        if (_swiped || event.phase != NSEventPhaseChanged || event.momentumPhase) return;
        _dx += event.scrollingDeltaX;
        _dy += event.scrollingDeltaY;
        int64_t direction = loupe_swipe(_dx, _dy);
        if (direction) { _swiped = YES; LPEvent(direction > 0 ? @"next" : @"previous", @"", 0); }
    } else [super scrollWheel:event];
}
- (NSMenu *)menuForEvent:(NSEvent *)event { return LPContextMenu(_path); }
- (void)mouseEntered:(NSEvent *)event { LPHover(YES); }
- (void)mouseMoved:(NSEvent *)event { LPHover(YES); }
- (void)mouseExited:(NSEvent *)event { LPHover(NO); }
@end
