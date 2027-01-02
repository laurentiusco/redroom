#import "Window.h"
#import <Vision/Vision.h>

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

// Interactive Vision-backed Live Text overlay (select & copy specific text lines or open links directly on photos).
LP_DIRECT_MEMBERS
@interface LPLiveTextLine : NSObject
@property (nonatomic) NSString *text;
@property (nonatomic) CGRect normBox; // Vision normalized [0..1], bottom-left origin
@property (nonatomic) NSURL *linkURL;
@end
@implementation LPLiveTextLine
@end

LP_DIRECT_MEMBERS
@interface LPDocument : NSImageView
@property (nonatomic, weak) LPCanvas *owner;
@property (nonatomic) BOOL dragging;
@property (nonatomic) NSArray<LPLiveTextLine *> *liveLines;
@property (nonatomic) NSMutableIndexSet *selectedLines;
@property (nonatomic) BOOL showAllLiveText;
- (BOOL)canPan;
- (NSString *)selectedLiveText;
- (void)clearLiveText;
@end

@implementation LPDocument {
    BOOL _selectingText;
    NSPoint _selStart;
    NSPoint _selCur;
    NSInteger _hoverLineIdx;
}
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _selectedLines = [NSMutableIndexSet indexSet];
        _hoverLineIdx = -1;
    }
    return self;
}
- (BOOL)acceptsFirstResponder { return NO; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
- (BOOL)canPan {
    NSSize size = self.owner.contentSize;
    double m = self.owner.magnification;
    return self.frame.size.width * m > size.width + 0.5 || self.frame.size.height * m > size.height + 0.5;
}
- (void)clearLiveText {
    _liveLines = nil;
    [_selectedLines removeAllIndexes];
    _showAllLiveText = NO;
    _selectingText = NO;
    _hoverLineIdx = -1;
    self.needsDisplay = YES;
}
- (NSRect)rectForNormBox:(CGRect)nb {
    NSRect b = self.bounds;
    return NSMakeRect(nb.origin.x * b.size.width, nb.origin.y * b.size.height,
                      nb.size.width * b.size.width, nb.size.height * b.size.height);
}
- (NSInteger)lineIndexAtPoint:(NSPoint)pt {
    for (NSUInteger i = 0; i < _liveLines.count; i++) {
        NSRect r = NSInsetRect([self rectForNormBox:_liveLines[i].normBox], -4, -3);
        if (NSPointInRect(pt, r)) return (NSInteger)i;
    }
    return -1;
}
- (NSString *)selectedLiveText {
    if (!_selectedLines.count || !_liveLines.count) return nil;
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    [_selectedLines enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL *stop) {
        if (idx < self->_liveLines.count) [parts addObject:self->_liveLines[idx].text];
    }];
    return parts.count ? [parts componentsJoinedByString:LPS("\n")] : nil;
}
- (void)drawRect:(NSRect)dirtyRect {
    [super drawRect:dirtyRect];
    if (!_liveLines.count) return;
    if (_showAllLiveText) {
        for (NSUInteger i = 0; i < _liveLines.count; i++) {
            if ([_selectedLines containsIndex:i]) continue;
            NSRect r = NSInsetRect([self rectForNormBox:_liveLines[i].normBox], -2, -1);
            [[NSColor colorWithWhite:1 alpha:0.16] setFill];
            [[NSBezierPath bezierPathWithRoundedRect:r xRadius:3 yRadius:3] fill];
            [[NSColor colorWithWhite:1 alpha:0.42] setStroke];
            NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:r xRadius:3 yRadius:3];
            p.lineWidth = 1.0 / MAX(1.0, self.owner.magnification);
            [p stroke];
        }
    }
    if (_selectedLines.count) {
        NSColor *selFill = [NSColor.controlAccentColor colorWithAlphaComponent:0.38];
        NSColor *selBorder = [NSColor.controlAccentColor colorWithAlphaComponent:0.85];
        [_selectedLines enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL *stop) {
            if (idx >= self->_liveLines.count) return;
            NSRect r = NSInsetRect([self rectForNormBox:self->_liveLines[idx].normBox], -2, -1);
            [selFill setFill];
            [[NSBezierPath bezierPathWithRoundedRect:r xRadius:3 yRadius:3] fill];
            [selBorder setStroke];
            NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:r xRadius:3 yRadius:3];
            p.lineWidth = 1.2 / MAX(1.0, self.owner.magnification);
            [p stroke];
        }];
    }
}
- (void)mouseMoved:(NSEvent *)event {
    if (!_liveLines.count) return;
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    NSInteger idx = [self lineIndexAtPoint:pt];
    if (idx != _hoverLineIdx) {
        _hoverLineIdx = idx;
        if (idx >= 0) {
            if (_liveLines[(NSUInteger)idx].linkURL) [NSCursor.pointingHandCursor set];
            else [NSCursor.IBeamCursor set];
        } else if (self.canPan) {
            [NSCursor.openHandCursor set];
        } else {
            [NSCursor.arrowCursor set];
        }
    }
}
- (void)mouseDown:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    NSInteger hit = [self lineIndexAtPoint:pt];
    if (hit >= 0) {
        LPLiveTextLine *ln = _liveLines[(NSUInteger)hit];
        if (ln.linkURL && event.clickCount == 1 && (event.modifierFlags & NSEventModifierFlagCommand)) {
            [NSWorkspace.sharedWorkspace openURL:ln.linkURL];
            return;
        }
        _selectingText = YES;
        _selStart = pt;
        _selCur = pt;
        [_selectedLines removeAllIndexes];
        [_selectedLines addIndex:(NSUInteger)hit];
        self.needsDisplay = YES;
        if (event.clickCount == 2) {
            // Double-click copies the tapped line immediately with haptic confirmation.
            NSPasteboard *pb = NSPasteboard.generalPasteboard;
            [pb clearContents];
            [pb setString:ln.text forType:NSPasteboardTypeString];
            LPHaptic(NSHapticFeedbackPatternGeneric);
            LPToastC("Copied line");
            _selectingText = NO;
        }
        return;
    }
    if (_selectedLines.count) {
        [_selectedLines removeAllIndexes];
        self.needsDisplay = YES;
    }
    if (event.clickCount == 2) [_owner adjust:@"toggle" amount:0 event:event];
    else if (self.canPan) { self.dragging = YES; [NSCursor.closedHandCursor push]; }
}
- (void)mouseDragged:(NSEvent *)event {
    if (_selectingText) {
        _selCur = [self convertPoint:event.locationInWindow fromView:nil];
        NSRect dragR = NSMakeRect(MIN(_selStart.x, _selCur.x), MIN(_selStart.y, _selCur.y),
                                  MAX(4, fabs(_selCur.x - _selStart.x)), MAX(4, fabs(_selCur.y - _selStart.y)));
        [_selectedLines removeAllIndexes];
        for (NSUInteger i = 0; i < _liveLines.count; i++) {
            NSRect lr = [self rectForNormBox:_liveLines[i].normBox];
            if (NSIntersectsRect(dragR, lr)) [_selectedLines addIndex:i];
        }
        self.needsDisplay = YES;
        return;
    }
    if (!self.dragging) return;
    NSClipView *clip = _owner.contentView;
    NSRect r = clip.bounds;
    r.origin.x -= event.deltaX / _owner.magnification;
    r.origin.y += event.deltaY / _owner.magnification;
    [clip scrollToPoint:[clip constrainBoundsRect:r].origin];
    [_owner reflectScrolledClipView:clip];
}
- (void)mouseUp:(NSEvent *)event {
    if (_selectingText) {
        _selectingText = NO;
        NSString *sel = [self selectedLiveText];
        if (sel.length && _selectedLines.count > 1) {
            LPToastC("Press ⌘C to copy selected text");
        }
        return;
    }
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
    NSTimer *_liveTextTimer;
    uint64_t _liveTextGen;
    BOOL _wasFittedZoom;
    BOOL _was100Zoom;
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
    LPSetWindowCinemaChrome(self.window, YES);
}

- (void)scheduleLiveTextScanForImage:(NSImage *)img path:(NSString *)path {
    [_liveTextTimer invalidate];
    _liveTextTimer = nil;
    _liveTextGen++;
    LPDocument *doc = (LPDocument *)_photo;
    [doc clearLiveText];
    LPHost *owner = [self.window.delegate isKindOfClass:LPHost.class] ? (LPHost *)self.window.delegate : host;
    [owner.pane setLiveTextBadgeAvailable:NO active:NO];
    if (!img || !path.length) return;
    uint64_t gen = _liveTextGen;
    __weak LPCanvas *weakSelf = self;
    _liveTextTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:NO block:^(NSTimer *t) {
        LPCanvas *s = weakSelf;
        if (!s || s->_liveTextGen != gen || ![s->_path isEqual:path] || s->_videoHost.playingVideo) return;
        CGImageRef cg = [img CGImageForProposedRect:NULL context:nil hints:nil];
        if (!cg) return;
        CGImageRetain(cg);
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            VNRecognizeTextRequest *req = [VNRecognizeTextRequest new];
            req.recognitionLevel = VNRequestTextRecognitionLevelFast;
            req.usesLanguageCorrection = YES;
            VNImageRequestHandler *h = [[VNImageRequestHandler alloc] initWithCGImage:cg options:@{}];
            [h performRequests:@[req] error:nil];
            CGImageRelease(cg);
            NSMutableArray<LPLiveTextLine *> *lines = [NSMutableArray array];
            NSDataDetector *det = [NSDataDetector dataDetectorWithTypes:NSTextCheckingTypeLink error:nil];
            for (VNRecognizedTextObservation *obs in req.results) {
                VNRecognizedText *top = [obs topCandidates:1].firstObject;
                if (!top.string.length) continue;
                LPLiveTextLine *ln = [LPLiveTextLine new];
                ln.text = top.string;
                ln.normBox = obs.boundingBox;
                NSTextCheckingResult *m = [det firstMatchInString:top.string options:0 range:NSMakeRange(0, top.string.length)];
                if (m.URL) ln.linkURL = m.URL;
                [lines addObject:ln];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                LPCanvas *s2 = weakSelf;
                if (!s2 || s2->_liveTextGen != gen || ![s2->_path isEqual:path]) return;
                LPDocument *d2 = (LPDocument *)s2->_photo;
                d2.liveLines = lines;
                LPHost *ow = [s2.window.delegate isKindOfClass:LPHost.class] ? (LPHost *)s2.window.delegate : host;
                [ow.pane setLiveTextBadgeAvailable:(lines.count > 0) active:d2.showAllLiveText];
            });
        });
    }];
}

- (BOOL)copyLiveTextSelectionIfAny {
    LPDocument *doc = (LPDocument *)_photo;
    NSString *sel = [doc selectedLiveText];
    if (!sel.length) return NO;
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    [pb clearContents];
    [pb setString:sel forType:NSPasteboardTypeString];
    LPHaptic(NSHapticFeedbackPatternGeneric);
    LPToastC("Copied selected text");
    return YES;
}

- (void)toggleLiveTextHighlight {
    if (_videoHost && _videoHost.playingVideo) {
        [_videoHost toggleLiveTextOnPausedFrame];
        return;
    }
    LPDocument *doc = (LPDocument *)_photo;
    if (!doc.liveLines.count) {
        LPToastC("No text detected in image");
        return;
    }
    doc.showAllLiveText = !doc.showAllLiveText;
    if (doc.showAllLiveText && !doc.selectedLines.count) {
        [doc.selectedLines addIndexesInRange:NSMakeRange(0, doc.liveLines.count)];
    } else if (!doc.showAllLiveText) {
        [doc.selectedLines removeAllIndexes];
    }
    doc.needsDisplay = YES;
    LPHost *ow = [self.window.delegate isKindOfClass:LPHost.class] ? (LPHost *)self.window.delegate : host;
    [ow.pane setLiveTextBadgeAvailable:YES active:doc.showAllLiveText];
    if (doc.showAllLiveText) LPToastC("Live Text active — drag to select or ⌘C to copy");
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
    BOOL keepAirPlayPhoto = (_videoHost && _videoHost.isAirPlayCasting);
    BOOL keepCastPhoto = (_videoHost && _videoHost.isChromecastCasting);
    BOOL keepPhotoCast = keepAirPlayPhoto || keepCastPhoto;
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
    LPSetWindowCinemaChrome(self.window, YES);
    if (!image) {
        [self scheduleLiveTextScanForImage:nil path:nil];
        LPZoomLabel(@"Fit");
        return;
    }
    if (reset || pathChanged) [self scheduleLiveTextScanForImage:image.image path:path];
    if (keepAirPlayPhoto && image.image) {
        [_videoHost castPhotoImage:image.image path:path openPicker:NO];
    } else if (keepCastPhoto && image.image) {
        [_videoHost castPhotoToChromecast:image.image path:path device:nil];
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
    if ([action isEqual:@"live"]) {
        BOOL nowFit = (BOOL)lens.fitted;
        BOOL now100 = (lens.percent >= 98 && lens.percent <= 102);
        if ((nowFit && !_wasFittedZoom) || (now100 && !_was100Zoom)) {
            LPHaptic(NSHapticFeedbackPatternAlignment);
        }
        _wasFittedZoom = nowFit;
        _was100Zoom = now100;
    } else {
        _wasFittedZoom = (BOOL)lens.fitted;
        _was100Zoom = (lens.percent == 100);
    }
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
- (void)mouseMoved:(NSEvent *)event {
    LPHover(YES);
    [(LPDocument *)_photo mouseMoved:event];
}
- (void)mouseExited:(NSEvent *)event { LPHover(NO); }
@end
