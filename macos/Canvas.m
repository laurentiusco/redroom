#import "Window.h"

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

LP_DIRECT_MEMBERS
@interface LPDocument : NSImageView
@property (nonatomic, weak) LPCanvas *owner;
@property (nonatomic) BOOL dragging;
- (BOOL)canPan;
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

LP_DIRECT_MEMBERS
@interface LPCanvas ()
- (void)stopFrameAnimation;
- (void)stopLivePlayer;
- (void)stopVideoPlayer;
- (void)scheduleNextFrame;
- (void)recenter;
@end

@implementation LPCanvas {
    BOOL _fitted, _swiped;
    double _dx, _dy;
    NSTimer *_frameTimer;
    NSArray<NSImage *> *_animFrames;
    NSArray<NSNumber *> *_animDelays;
    NSUInteger _animIndex;
    AVPlayerLayer *_liveLayer;
    AVPlayer *_livePlayer;
    id _liveEndObs;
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
        doc.preferredImageDynamicRange = NSImageDynamicRangeHigh;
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

- (void)dealloc {
    [self stopMedia];
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)stopFrameAnimation {
    [_frameTimer invalidate];
    _frameTimer = nil;
    _animFrames = nil;
    _animDelays = nil;
    _animIndex = 0;
}

- (void)stopLivePlayer {
    if (_liveEndObs) {
        [NSNotificationCenter.defaultCenter removeObserver:_liveEndObs];
        _liveEndObs = nil;
    }
    [_livePlayer pause];
    _livePlayer = nil;
    [_liveLayer removeFromSuperlayer];
    _liveLayer = nil;
}

- (void)stopVideoPlayer {
    [_videoHost stop];
    _videoHost.hidden = YES;
}

- (void)stopMedia {
    [self stopFrameAnimation];
    [self stopLivePlayer];
    [self stopVideoPlayer];
}

- (void)scheduleNextFrame {
    if (_animFrames.count < 2) return;
    double delay = (_animIndex < _animDelays.count) ? _animDelays[_animIndex].doubleValue : 0.1;
    if (delay < 0.02) delay = 0.02;
    __weak LPCanvas *weakSelf = self;
    _frameTimer = [NSTimer scheduledTimerWithTimeInterval:delay repeats:NO block:^(NSTimer *t) {
        LPCanvas *s = weakSelf;
        if (!s || s->_animFrames.count < 2) return;
        s->_animIndex = (s->_animIndex + 1) % s->_animFrames.count;
        s->_photo.image = s->_animFrames[s->_animIndex];
        [s scheduleNextFrame];
    }];
}

- (void)showVideo:(NSString *)path {
    if (_videoHost && !_videoHost.hidden && [_videoHost.currentPath isEqualToString:path] && _videoHost.playingVideo) {
        LPUpdateToolbarForContext(host);
        return;
    }
    [self stopFrameAnimation];
    [self stopLivePlayer];
    _path = path;
    _photo.image = nil;
    if (!_videoHost) {
        _videoHost = [[LPVideoHostView alloc] initWithFrame:self.bounds];
        _videoHost.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        [self addSubview:_videoHost];
    }
    _videoHost.frame = self.bounds;
    _videoHost.hidden = NO;
    [_videoHost openPath:path];
    if (!LPIsAudioPath(path)) LPZoomLabel(@"Fit");
    LPUpdateToolbarForContext(host);
}

- (void)playLivePhoto:(BOOL)active {
    if (!active) { [self stopLivePlayer]; return; }
    if (!_path || !LPPhotoIsLive(_path)) return;
    if (_livePlayer) { [self stopLivePlayer]; return; }
    NSString *targetPath = _path;
    __weak LPCanvas *weakSelf = self;
    LPPhotoRequestLiveVideo(targetPath, ^(AVPlayerItem *item) {
        LPCanvas *s = weakSelf;
        if (!s || ![s->_path isEqual:targetPath] || !item) return;
        [s stopLivePlayer];
        s->_livePlayer = [AVPlayer playerWithPlayerItem:item];
        s->_liveLayer = [AVPlayerLayer playerLayerWithPlayer:s->_livePlayer];
        s->_liveLayer.frame = s->_photo.bounds;
        s->_liveLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
        s->_photo.wantsLayer = YES;
        [s->_photo.layer addSublayer:s->_liveLayer];
        s->_liveEndObs = [NSNotificationCenter.defaultCenter addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                                                                         object:item queue:NSOperationQueue.mainQueue
                                                                     usingBlock:^(NSNotification *note) {
            [weakSelf stopLivePlayer];
        }];
        [s->_livePlayer play];
    });
}

- (void)show:(LPImage *)image path:(NSString *)path fade:(BOOL)fade {
    BOOL pathChanged = ![_path isEqual:path];
    BOOL reset = pathChanged || !NSEqualSizes(_photo.frame.size, image.pixels);
    [self stopFrameAnimation];
    BOOL keepPhotoCast = (_videoHost && _videoHost.isAirPlayCasting);
    if (pathChanged) {
        [self stopLivePlayer];
        if (keepPhotoCast) {
            [_videoHost detachLocalVideoKeepingAirPlay];
            _videoHost.hidden = YES;
        } else {
            [self stopVideoPlayer];
        }
    }
    BOOL keepZoom = _zoomLocked && reset && image && _photo.image && !_fitted && pathChanged;
    double savedMag = self.magnification;
    NSPoint savedNorm = NSMakePoint(0.5, 0.5);
    if (keepZoom) {
        NSRect vis = self.contentView.bounds;
        NSSize oldSz = _photo.frame.size;
        if (oldSz.width > 0 && oldSz.height > 0) {
            savedNorm = NSMakePoint(NSMidX(vis) / oldSz.width, NSMidY(vis) / oldSz.height);
        }
    }
    if (fade && reset && _photo.image) {
        CATransition *transition = [CATransition animation];
        transition.type = kCATransitionFade;
        transition.duration = 0.5;
        [self.layer addAnimation:transition forKey:@"slide"];
    }
    _path = path;
    _photo.image = image.image;
    if (!image) { LPZoomLabel(@"Fit"); return; }
    if (keepPhotoCast && image.image) {
        [_videoHost castPhotoImage:image.image path:path openPicker:NO];
    }
    if (image.frames.count > 1 && !NSWorkspace.sharedWorkspace.accessibilityDisplayShouldReduceMotion) {
        _animFrames = image.frames;
        _animDelays = image.delays;
        _animIndex = 0;
        [self scheduleNextFrame];
    }
    if (reset) {
        _photo.frame = (NSRect){NSZeroPoint, image.pixels};
        if (keepZoom) {
            NSSize size = self.contentSize, pixels = image.pixels;
            LPLens lens = {size.width, size.height, pixels.width, pixels.height,
                           self.window.backingScaleFactor ?: 2, savedMag, 0, 0, 0, 0};
            redroom_zoom(&lens, UTF8(@"end"), 0);
            _fitted = lens.fitted;
            self.minMagnification = MAX(0.001, lens.minimum);
            self.magnification = MAX(lens.minimum, savedMag);
            NSRect vis = self.contentView.bounds;
            NSPoint origin = NSMakePoint(savedNorm.x * pixels.width - vis.size.width / 2,
                                         savedNorm.y * pixels.height - vis.size.height / 2);
            vis.origin = origin;
            [self.contentView scrollToPoint:[self.contentView constrainBoundsRect:vis].origin];
            [self reflectScrolledClipView:self.contentView];
            [self.window invalidateCursorRectsForView:_photo];
            LPZoomLabel(_fitted ? @"Fit" : [NSString stringWithFormat:@"%lld%%", lens.percent]);
        } else {
            [self adjust:@"initial" amount:0 event:nil];
        }
    }
}

- (void)adjust:(NSString *)action amount:(double)amount event:(NSEvent *)event {
    if (!_photo.image) return;
    NSSize size = self.contentSize, pixels = _photo.frame.size;
    LPLens lens = {size.width, size.height, pixels.width, pixels.height,
                   self.window.backingScaleFactor ?: 2, self.magnification, 0, 0, 0, _fitted};
    redroom_zoom(&lens, UTF8(action), amount);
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
    if (_videoHost) _videoHost.frame = self.bounds;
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
    if (_videoHost && !_videoHost.hidden) {
        if (event.phase == NSEventPhaseBegan) { _swiped = NO; _dx = _dy = 0; }
        if (_swiped || event.phase != NSEventPhaseChanged || event.momentumPhase) return;
        _dx += event.scrollingDeltaX;
        _dy += event.scrollingDeltaY;
        int64_t direction = redroom_swipe(_dx, _dy);
        if (direction) { _swiped = YES; LPEvent(direction > 0 ? @"next" : @"previous", @"", 0); }
        return;
    }
    if (!event.hasPreciseScrollingDeltas || (event.modifierFlags & NSEventModifierFlagCommand)) {
        if (event.momentumPhase || !event.scrollingDeltaY) return;
        double delta = event.scrollingDeltaY * (event.isDirectionInvertedFromDevice ? -1 : 1);
        [self adjust:event.hasPreciseScrollingDeltas ? @"scroll" : @"wheel" amount:delta event:event];
    } else if (_fitted && ![(LPDocument *)_photo canPan]) {
        if (event.phase == NSEventPhaseBegan) { _swiped = NO; _dx = _dy = 0; }
        if (_swiped || event.phase != NSEventPhaseChanged || event.momentumPhase) return;
        _dx += event.scrollingDeltaX;
        _dy += event.scrollingDeltaY;
        int64_t direction = redroom_swipe(_dx, _dy);
        if (direction) { _swiped = YES; LPEvent(direction > 0 ? @"next" : @"previous", @"", 0); }
    } else [super scrollWheel:event];
}
- (NSMenu *)menuForEvent:(NSEvent *)event { return LPContextMenu(_path); }
- (void)mouseEntered:(NSEvent *)event { LPHover(YES); }
- (void)mouseMoved:(NSEvent *)event { LPHover(YES); }
- (void)mouseExited:(NSEvent *)event { LPHover(NO); }
@end
