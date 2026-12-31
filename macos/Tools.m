#import "Window.h"
#import <Vision/Vision.h>
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>

static NSURL *UniqueOutURL(NSURL *dir, NSString *filename) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *candidate = [dir URLByAppendingPathComponent:filename];
    if (![fm fileExistsAtPath:candidate.path]) return candidate;
    NSString *stem = filename.stringByDeletingPathExtension;
    NSString *ext = filename.pathExtension;
    for (int n = 2; n < 10000; n++) {
        NSString *alt = ext.length ? [NSString stringWithFormat:@"%@ %d.%@", stem, n, ext]
                                   : [NSString stringWithFormat:@"%@ %d", stem, n];
        candidate = [dir URLByAppendingPathComponent:alt];
        if (![fm fileExistsAtPath:candidate.path]) return candidate;
    }
    return candidate;
}

static NSString *MakeUndoBackup(NSURL *srcURL) {
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:
                     [NSString stringWithFormat:@"redroom-undo-%@.%@", NSUUID.UUID.UUIDString, srcURL.pathExtension ?: @"img"]];
    if ([NSFileManager.defaultManager copyItemAtPath:srcURL.path toPath:tmp error:nil]) return tmp;
    return nil;
}

// Loads a full-resolution upright CGImage for any image path (disk raster, SVG, or Apple Photos).
// If scaleFactor > 1 for SVG, rasterizes at that multiplier.
static CGImageRef LoadUprightCGImage(NSString *path, CGFloat svgScale, NSDictionary **outProps, NSString **outUTI) {
    if (LPIsPhotoURI(path)) {
        LPImage *img = LPPhotoDecode(path, YES);
        if (!img.image) return NULL;
        CGImageRef cg = [img.image CGImageForProposedRect:NULL context:nil hints:nil];
        return cg ? CGImageRetain(cg) : NULL;
    }
    NSURL *url = [NSURL fileURLWithPath:path];
    if (LPIsSVGPath(path)) {
        NSImage *svg = [[NSImage alloc] initWithContentsOfURL:url];
        if (!svg.isValid || svg.size.width <= 0 || svg.size.height <= 0) return NULL;
        CGFloat mult = MAX(1.0, svgScale);
        size_t w = (size_t)MAX(1, llround(svg.size.width * mult));
        size_t h = (size_t)MAX(1, llround(svg.size.height * mult));
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(NULL, w, h, 8, 0, cs,
            kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
        CGColorSpaceRelease(cs);
        if (!ctx) return NULL;
        [NSGraphicsContext saveGraphicsState];
        NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithCGContext:ctx flipped:NO];
        [svg drawInRect:NSMakeRect(0, 0, w, h) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
        [NSGraphicsContext restoreGraphicsState];
        CGImageRef cg = CGBitmapContextCreateImage(ctx);
        CGContextRelease(ctx);
        return cg;
    }
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url,
        (__bridge CFDictionaryRef)@{(__bridge id)kCGImageSourceShouldCache: @NO});
    if (!src) return NULL;
    if (outUTI) *outUTI = (__bridge NSString *)CGImageSourceGetType(src);
    NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
    if (outProps) *outProps = props;
    NSInteger orient = [props[(__bridge id)kCGImagePropertyOrientation] integerValue];
    CGImageRef cg = NULL;
    if (orient <= 1) {
        cg = CGImageSourceCreateImageAtIndex(src, 0, (__bridge CFDictionaryRef)@{
            (__bridge id)kCGImageSourceShouldCacheImmediately: @YES,
        });
    } else {
        CGFloat pw = [props[(__bridge id)kCGImagePropertyPixelWidth] doubleValue];
        CGFloat ph = [props[(__bridge id)kCGImagePropertyPixelHeight] doubleValue];
        CGFloat maxDim = MAX(pw, ph);
        NSDictionary *opts = @{
            (__bridge id)kCGImageSourceCreateThumbnailFromImageAlways: @YES,
            (__bridge id)kCGImageSourceCreateThumbnailWithTransform: @YES,
            (__bridge id)kCGImageSourceShouldCacheImmediately: @YES,
            (__bridge id)kCGImageSourceThumbnailMaxPixelSize: @(MAX(1, maxDim)),
        };
        cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)opts);
    }
    CFRelease(src);
    return cg;
}

static CGImageRef ResizeCGImage(CGImageRef src, size_t maxEdge, double scalePct) {
    if (!src) return NULL;
    size_t sw = CGImageGetWidth(src), sh = CGImageGetHeight(src);
    if (sw == 0 || sh == 0) return NULL;
    double factor = 1.0;
    if (scalePct > 0.0 && scalePct < 1.0) factor = scalePct;
    else if (maxEdge > 0 && MAX(sw, sh) > maxEdge) factor = (double)maxEdge / (double)MAX(sw, sh);
    if (factor >= 0.999) return CGImageRetain(src);
    size_t dw = MAX((size_t)1, (size_t)llround(sw * factor));
    size_t dh = MAX((size_t)1, (size_t)llround(sh * factor));
    CGColorSpaceRef cs = CGImageGetColorSpace(src);
    BOOL releaseCS = NO;
    if (!cs || CGColorSpaceGetModel(cs) != kCGColorSpaceModelRGB) {
        cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        releaseCS = YES;
    }
    CGContextRef ctx = CGBitmapContextCreate(NULL, dw, dh, 8, 0, cs,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    if (releaseCS) CGColorSpaceRelease(cs);
    if (!ctx) return CGImageRetain(src);
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, dw, dh), src);
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    return out ?: CGImageRetain(src);
}

static CGImageRef RemoveBackgroundCGImage(CGImageRef src) {
    if (!src) return NULL;
    if (@available(macOS 14.0, *)) {
        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:src options:@{}];
        VNGenerateForegroundInstanceMaskRequest *req = [VNGenerateForegroundInstanceMaskRequest new];
        NSError *err = nil;
        if (![handler performRequests:@[req] error:&err]) return NULL;
        VNInstanceMaskObservation *obs = req.results.firstObject;
        if (!obs || !obs.allInstances.count) return NULL;
        CVPixelBufferRef maskBuf = [obs generateScaledMaskForImageForInstances:obs.allInstances
                                                            fromRequestHandler:handler error:&err];
        if (!maskBuf) return NULL;
        CIImage *fg = [CIImage imageWithCGImage:src];
        CIImage *mask = [CIImage imageWithCVPixelBuffer:maskBuf];
        CIImage *clear = [CIImage imageWithColor:CIColor.clearColor];
        CIFilter *blend = [CIFilter filterWithName:@"CIBlendWithMask"];
        [blend setValue:fg forKey:kCIInputImageKey];
        [blend setValue:clear forKey:kCIInputBackgroundImageKey];
        [blend setValue:mask forKey:kCIInputMaskImageKey];
        CIImage *outCI = blend.outputImage;
        CVPixelBufferRelease(maskBuf);
        if (!outCI) return NULL;
        static CIContext *ciCtx;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ ciCtx = [CIContext contextWithOptions:nil]; });
        return [ciCtx createCGImage:outCI fromRect:fg.extent];
    }
    return NULL;
}

static BOOL WriteCGImageToURL(CGImageRef cg, NSURL *dstURL, NSString *uti, double quality, NSDictionary *metadata, BOOL stripMeta) {
    if (!cg || !dstURL || !uti.length) return NO;
    if ([uti isEqualToString:@"com.adobe.pdf"]) {
        CGRect media = CGRectMake(0, 0, CGImageGetWidth(cg), CGImageGetHeight(cg));
        CGContextRef pdf = CGPDFContextCreateWithURL((__bridge CFURLRef)dstURL, &media, NULL);
        if (!pdf) return NO;
        CGPDFContextBeginPage(pdf, NULL);
        CGContextDrawImage(pdf, media, cg);
        CGPDFContextEndPage(pdf);
        CGPDFContextClose(pdf);
        CGContextRelease(pdf);
        return YES;
    }
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)dstURL,
                                                                 (__bridge CFStringRef)uti, 1, NULL);
    if (!dest) return NO;
    NSMutableDictionary *opts = [NSMutableDictionary dictionary];
    if ([uti isEqualToString:@"public.jpeg"] || [uti isEqualToString:@"public.heic"] || [uti isEqualToString:@"public.avif"]) {
        opts[(__bridge id)kCGImageDestinationLossyCompressionQuality] = @(MAX(0.1, MIN(1.0, quality)));
    }
    if (!stripMeta && metadata) {
        for (id key in @[(__bridge id)kCGImagePropertyExifDictionary,
                         (__bridge id)kCGImagePropertyGPSDictionary,
                         (__bridge id)kCGImagePropertyIPTCDictionary,
                         (__bridge id)kCGImagePropertyTIFFDictionary]) {
            if (metadata[key]) opts[key] = metadata[key];
        }
        if (opts[(__bridge id)kCGImagePropertyTIFFDictionary]) {
            NSMutableDictionary *tiff = [opts[(__bridge id)kCGImagePropertyTIFFDictionary] mutableCopy];
            [tiff removeObjectForKey:(__bridge id)kCGImagePropertyTIFFOrientation];
            opts[(__bridge id)kCGImagePropertyTIFFDictionary] = tiff;
        }
    }
    opts[(__bridge id)kCGImagePropertyOrientation] = @1;
    CGImageDestinationAddImage(dest, cg, (__bridge CFDictionaryRef)opts);
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    return ok;
}

#pragma mark - Vision OCR & Subject Cutout

void LPOcrImage(LPHost *target, NSString *path) {
    if (!path.length || LPIsVideoPath(path)) return;
    LPRunOnHost(target, ^BOOL { LPToast(@"Recognizing text…"); return YES; });
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            CGImageRef cg = LoadUprightCGImage(path, 2.0, nil, nil);
            if (!cg) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    LPRunOnHost(target, ^BOOL { LPToast(@"Couldn’t read image"); return YES; });
                });
                return;
            }
            VNRecognizeTextRequest *req = [VNRecognizeTextRequest new];
            req.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
            req.usesLanguageCorrection = YES;
            VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:cg options:@{}];
            BOOL ok = [handler performRequests:@[req] error:nil];
            CGImageRelease(cg);
            NSMutableArray<NSString *> *lines = [NSMutableArray array];
            if (ok) {
                for (VNRecognizedTextObservation *obs in req.results) {
                    NSString *s = [obs topCandidates:1].firstObject.string;
                    if (s.length) [lines addObject:s];
                }
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                LPRunOnHost(target, ^BOOL {
                    if (!lines.count) {
                        LPToast(@"No text found");
                        return YES;
                    }
                    NSString *joined = [lines componentsJoinedByString:@"\n"];
                    NSPasteboard *pb = NSPasteboard.generalPasteboard;
                    [pb clearContents];
                    [pb setString:joined forType:NSPasteboardTypeString];
                    LPToast(lines.count == 1 ? @"Copied 1 line of text"
                            : [NSString stringWithFormat:@"Copied %lu lines of text", (unsigned long)lines.count]);
                    return YES;
                });
            });
        }
    });
}

void LPCopySubject(LPHost *target, NSString *path) {
    if (!path.length || LPIsVideoPath(path)) return;
    LPRunOnHost(target, ^BOOL { LPToast(@"Lifting subject…"); return YES; });
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            CGImageRef cg = LoadUprightCGImage(path, 2.0, nil, nil);
            CGImageRef cut = RemoveBackgroundCGImage(cg);
            if (cg) CGImageRelease(cg);
            NSData *pngData = nil;
            if (cut) {
                NSMutableData *buf = [NSMutableData data];
                CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)buf,
                    (__bridge CFStringRef)@"public.png", 1, NULL);
                if (dest) {
                    CGImageDestinationAddImage(dest, cut, NULL);
                    if (CGImageDestinationFinalize(dest)) pngData = buf;
                    CFRelease(dest);
                }
                CGImageRelease(cut);
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                LPRunOnHost(target, ^BOOL {
                    if (!pngData.length) {
                        LPToast(@"No foreground subject found");
                        return YES;
                    }
                    NSPasteboard *pb = NSPasteboard.generalPasteboard;
                    [pb clearContents];
                    [pb setData:pngData forType:NSPasteboardTypePNG];
                    NSImage *img = [[NSImage alloc] initWithData:pngData];
                    if (img.TIFFRepresentation) [pb setData:img.TIFFRepresentation forType:NSPasteboardTypeTIFF];
                    LPToast(@"Copied subject (transparent PNG)");
                    return YES;
                });
            });
        }
    });
}

#pragma mark - Strip EXIF & GPS Metadata

static BOOL StripMetadataSingleFile(NSURL *url) {
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url,
        (__bridge CFDictionaryRef)@{(__bridge id)kCGImageSourceShouldCache: @NO});
    if (!src) return NO;
    NSString *uti = (__bridge NSString *)CGImageSourceGetType(src);
    size_t count = CGImageSourceGetCount(src);
    if (!uti.length || count != 1) { CFRelease(src); return NO; }

    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *scratch = [fm URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask
                       appropriateForURL:url create:YES error:nil];
    if (!scratch) { CFRelease(src); return NO; }
    NSURL *temp = [scratch URLByAppendingPathComponent:url.lastPathComponent];

    NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
    NSInteger orient = MAX(1, [props[(__bridge id)kCGImagePropertyOrientation] integerValue]);
    BOOL wrote = NO;

    // Try lossless copy with sensitive metadata dictionaries nulled out first.
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)temp,
                                                                 (__bridge CFStringRef)uti, 1, NULL);
    if (dest) {
        NSDictionary *stripOpts = @{
            (__bridge id)kCGImageDestinationMergeMetadata: @YES,
            (__bridge id)kCGImageDestinationOrientation: @(orient),
            (__bridge id)kCGImagePropertyExifDictionary: (id)kCFNull,
            (__bridge id)kCGImagePropertyGPSDictionary: (id)kCFNull,
            (__bridge id)kCGImagePropertyIPTCDictionary: (id)kCFNull,
            (__bridge id)kCGImagePropertyTIFFDictionary: (id)kCFNull,
            (__bridge id)kCGImagePropertyMakerAppleDictionary: (id)kCFNull,
            (__bridge id)kCGImagePropertyMakerCanonDictionary: (id)kCFNull,
            (__bridge id)kCGImagePropertyMakerNikonDictionary: (id)kCFNull,
            (__bridge id)kCGImagePropertyMakerMinoltaDictionary: (id)kCFNull,
            (__bridge id)kCGImagePropertyMakerFujiDictionary: (id)kCFNull,
            (__bridge id)kCGImagePropertyMakerOlympusDictionary: (id)kCFNull,
            (__bridge id)kCGImagePropertyMakerPentaxDictionary: (id)kCFNull,
            (__bridge id)kCGImagePropertyExifAuxDictionary: (id)kCFNull,
        };
        wrote = CGImageDestinationCopyImageSource(dest, src, (__bridge CFDictionaryRef)stripOpts, NULL);
        CFRelease(dest);
    }
    CFRelease(src);

    // Fallback: re-encode upright pixels cleanly without metadata.
    if (!wrote) {
        CGImageRef cg = LoadUprightCGImage(url.path, 1.0, nil, nil);
        if (cg) {
            wrote = WriteCGImageToURL(cg, temp, uti, 0.94, nil, YES);
            CGImageRelease(cg);
        }
    }
    BOOL ok = wrote && [fm replaceItemAtURL:url withItemAtURL:temp backupItemName:nil options:0 resultingItemURL:nil error:nil];
    [fm removeItemAtURL:scratch error:nil];
    return ok;
}

void LPStripMetadataPaths(LPHost *target, NSArray<NSString *> *paths) {
    NSMutableArray<NSString *> *eligible = [NSMutableArray array];
    for (NSString *p in paths) if (LPCanStripPath(p)) [eligible addObject:p];
    if (!eligible.count) {
        LPRunOnHost(target, ^BOOL { LPToast(@"No writable image files to strip"); return YES; });
        return;
    }
    if (eligible.count == 1) {
        NSString *p = eligible[0];
        NSURL *url = [NSURL fileURLWithPath:p];
        NSString *backup = MakeUndoBackup(url);
        BOOL ok = StripMetadataSingleFile(url);
        if (ok && backup) {
            [target dispatchData:@"backup" data:LPEncodePaths(@[p, backup, @"Undo Strip Metadata"]) number:0];
            LPRunOnHost(target, ^BOOL { LPToast(@"Stripped EXIF & GPS  ·  ⌘Z to undo"); return YES; });
        } else {
            if (backup) [NSFileManager.defaultManager removeItemAtPath:backup error:nil];
            LPRunOnHost(target, ^BOOL { LPToast(ok ? @"Stripped EXIF & GPS" : @"Couldn’t strip metadata"); return YES; });
        }
        return;
    }
    LPRunOnHost(target, ^BOOL { LPToast([NSString stringWithFormat:@"Stripping metadata from %lu items…", (unsigned long)eligible.count]); return YES; });
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        __block atomic_int done = 0;
        dispatch_apply(eligible.count, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t i) {
            @autoreleasepool {
                if (StripMetadataSingleFile([NSURL fileURLWithPath:eligible[i]])) atomic_fetch_add(&done, 1);
            }
        });
        int count = atomic_load(&done);
        dispatch_async(dispatch_get_main_queue(), ^{
            for (NSString *p in eligible) [target.images invalidate:p];
            [target dispatch:@"sync" value:@"" number:0];
            LPRunOnHost(target, ^BOOL {
                LPToast([NSString stringWithFormat:@"Stripped EXIF & GPS from %d items", count]);
                return YES;
            });
        });
    });
}

void LPSetWallpaper(LPHost *target, NSString *path) {
    if (!LPCanReadDiskFile(path) || LPIsVideoPath(path) || LPIsSVGPath(path)) return;
    NSURL *url = [NSURL fileURLWithPath:path];
    NSScreen *screen = target.window.screen ?: NSScreen.mainScreen;
    BOOL ok = [NSWorkspace.sharedWorkspace setDesktopImageURL:url forScreen:screen options:@{} error:nil];
    LPRunOnHost(target, ^BOOL { LPToast(ok ? @"Desktop wallpaper updated" : @"Couldn’t set wallpaper"); return YES; });
}

void LPTransferPathsToFolder(LPHost *target, NSArray<NSString *> *paths, BOOL move) {
    NSMutableArray<NSString *> *eligible = [NSMutableArray array];
    for (NSString *p in paths) {
        if (move ? LPCanModifyDiskFile(p) : LPCanReadDiskFile(p)) [eligible addObject:p];
    }
    if (!eligible.count) return;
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
        NSFileManager *fm = NSFileManager.defaultManager;
        NSUInteger moved = 0;
        for (NSString *p in eligible) {
            NSURL *src = [NSURL fileURLWithPath:p];
            NSURL *dst = UniqueOutURL(panel.URL, p.lastPathComponent);
            BOOL ok = move ? [fm moveItemAtURL:src toURL:dst error:nil] : [fm copyItemAtURL:src toURL:dst error:nil];
            if (ok) moved++;
        }
        LPRunOnHost(target, ^BOOL {
            if (moved > 0) {
                NSString *verb = move ? @"Moved" : @"Copied";
                LPToast(moved == 1
                    ? [NSString stringWithFormat:@"%@ to %@", verb, panel.URL.lastPathComponent]
                    : [NSString stringWithFormat:@"%@ %lu items to %@", verb, (unsigned long)moved, panel.URL.lastPathComponent]);
                if (move) [target dispatch:@"changed" value:@"" number:0];
            } else {
                LPToast(move ? @"Couldn’t move files" : @"Couldn’t copy files");
            }
            return YES;
        });
    }];
}

#pragma mark - Interactive Quick Crop Overlay

typedef NS_ENUM(NSInteger, LPCropDrag) {
    LPCropDragNone = 0,
    LPCropDragMove,
    LPCropDragTL, LPCropDragTR, LPCropDragBL, LPCropDragBR,
    LPCropDragL, LPCropDragR, LPCropDragT, LPCropDragB,
};

@implementation LPCropView {
    NSImage *_displayImage;
    NSRect _imgRect;
    NSRect _cropNorm; // normalized [0..1] in AppKit bottom-left coordinates
    CGFloat _aspect;  // 0 = free, else w/h
    LPCropDrag _drag;
    NSPoint _dragStart;
    NSRect _dragStartNorm;
    NSView *_bar;
    NSSegmentedControl *_aspectSeg;
    NSTextField *_dimLabel;
    NSButton *_applyBtn;
    NSButton *_saveCopyBtn;
    NSButton *_cancelBtn;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layer.backgroundColor = [NSColor colorWithWhite:0.06 alpha:0.96].CGColor;
        _cropNorm = NSMakeRect(0.1, 0.1, 0.8, 0.8);

        _bar = [NSView new];
        _bar.wantsLayer = YES;
        _bar.layer.backgroundColor = [NSColor colorWithWhite:0.12 alpha:0.94].CGColor;
        _bar.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.16].CGColor;
        _bar.layer.borderWidth = 1;
        _bar.layer.cornerRadius = 14;
        [self addSubview:_bar];

        _aspectSeg = [NSSegmentedControl segmentedControlWithLabels:@[@"Free", @"1:1", @"4:3", @"16:9", @"3:2"]
                                                       trackingMode:NSSegmentSwitchTrackingSelectOne
                                                             target:self action:@selector(aspectChanged:)];
        _aspectSeg.selectedSegment = 0;
        _aspectSeg.controlSize = NSControlSizeSmall;
        [_bar addSubview:_aspectSeg];

        _dimLabel = [NSTextField labelWithString:@""];
        _dimLabel.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightMedium];
        _dimLabel.textColor = NSColor.secondaryLabelColor;
        _dimLabel.alignment = NSTextAlignmentCenter;
        [_bar addSubview:_dimLabel];

        _cancelBtn = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancelCrop:)];
        _cancelBtn.controlSize = NSControlSizeSmall;
        _cancelBtn.keyEquivalent = @"\033";
        [_bar addSubview:_cancelBtn];

        _saveCopyBtn = [NSButton buttonWithTitle:@"Save Copy…" target:self action:@selector(saveCopy:)];
        _saveCopyBtn.controlSize = NSControlSizeSmall;
        [_bar addSubview:_saveCopyBtn];

        _applyBtn = [NSButton buttonWithTitle:@"Apply" target:self action:@selector(applyCrop:)];
        _applyBtn.controlSize = NSControlSizeSmall;
        _applyBtn.bezelColor = NSColor.controlAccentColor;
        _applyBtn.keyEquivalent = @"\r";
        [_bar addSubview:_applyBtn];
    }
    return self;
}

- (void)dealloc {
    if (_sourceCG) CGImageRelease(_sourceCG);
}

- (BOOL)acceptsFirstResponder { return YES; }

- (void)beginForPath:(NSString *)path image:(NSImage *)image {
    if (_sourceCG) { CGImageRelease(_sourceCG); _sourceCG = NULL; }
    _path = path;
    _sourceCG = LoadUprightCGImage(path, 1.0, nil, nil);
    if (_sourceCG) {
        _displayImage = [[NSImage alloc] initWithCGImage:_sourceCG
            size:NSMakeSize(CGImageGetWidth(_sourceCG), CGImageGetHeight(_sourceCG))];
    } else {
        _displayImage = image;
    }
    _cropNorm = NSMakeRect(0.08, 0.08, 0.84, 0.84);
    _aspect = 0;
    _aspectSeg.selectedSegment = 0;
    _applyBtn.hidden = !LPCanStripPath(path); // writable raster formats we can overwrite cleanly
    [self updateDimLabel];
    self.needsLayout = YES;
    self.needsDisplay = YES;
}

- (NSRect)computeImageRect {
    NSSize sz = _displayImage ? _displayImage.size : NSZeroSize;
    if (sz.width <= 0 || sz.height <= 0) return NSZeroRect;
    NSRect avail = NSMakeRect(28, 76, MAX(40, self.bounds.size.width - 56), MAX(40, self.bounds.size.height - 104));
    CGFloat scale = MIN(avail.size.width / sz.width, avail.size.height / sz.height);
    CGFloat w = floor(sz.width * scale), h = floor(sz.height * scale);
    return NSMakeRect(floor(NSMidX(avail) - w / 2), floor(NSMidY(avail) - h / 2), w, h);
}

- (NSRect)cropViewRect {
    return NSMakeRect(_imgRect.origin.x + _cropNorm.origin.x * _imgRect.size.width,
                      _imgRect.origin.y + _cropNorm.origin.y * _imgRect.size.height,
                      _cropNorm.size.width * _imgRect.size.width,
                      _cropNorm.size.height * _imgRect.size.height);
}

- (void)updateDimLabel {
    size_t pw = _sourceCG ? CGImageGetWidth(_sourceCG) : (size_t)_displayImage.size.width;
    size_t ph = _sourceCG ? CGImageGetHeight(_sourceCG) : (size_t)_displayImage.size.height;
    size_t cw = MAX((size_t)1, (size_t)llround(_cropNorm.size.width * pw));
    size_t ch = MAX((size_t)1, (size_t)llround(_cropNorm.size.height * ph));
    _dimLabel.stringValue = [NSString stringWithFormat:@"%zu × %zu", cw, ch];
}

- (void)layout {
    [super layout];
    _imgRect = [self computeImageRect];
    CGFloat bw = MIN(self.bounds.size.width - 28, _applyBtn.hidden ? 500 : 570);
    _bar.frame = NSMakeRect(floor(NSMidX(self.bounds) - bw / 2), 18, bw, 40);
    _aspectSeg.frame = NSMakeRect(10, 9, 218, 22);
    CGFloat rx = bw - 10;
    if (!_applyBtn.hidden) {
        rx -= 64;
        _applyBtn.frame = NSMakeRect(rx, 8, 64, 24);
        rx -= 6;
    }
    rx -= 92;
    _saveCopyBtn.frame = NSMakeRect(rx, 8, 92, 24);
    rx -= 68;
    _cancelBtn.frame = NSMakeRect(rx, 8, 62, 24);
    _dimLabel.frame = NSMakeRect(232, 11, MAX(40, rx - 236), 18);
    self.needsDisplay = YES;
}

- (void)drawRect:(NSRect)dirtyRect {
    if (!_displayImage || NSIsEmptyRect(_imgRect)) return;
    [_displayImage drawInRect:_imgRect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1.0];
    NSRect cr = [self cropViewRect];

    // Dim outside crop area
    [[NSColor colorWithWhite:0 alpha:0.62] setFill];
    NSRectFillUsingOperation(NSMakeRect(_imgRect.origin.x, NSMaxY(cr), _imgRect.size.width, NSMaxY(_imgRect) - NSMaxY(cr)), NSCompositingOperationSourceOver);
    NSRectFillUsingOperation(NSMakeRect(_imgRect.origin.x, _imgRect.origin.y, _imgRect.size.width, cr.origin.y - _imgRect.origin.y), NSCompositingOperationSourceOver);
    NSRectFillUsingOperation(NSMakeRect(_imgRect.origin.x, cr.origin.y, cr.origin.x - _imgRect.origin.x, cr.size.height), NSCompositingOperationSourceOver);
    NSRectFillUsingOperation(NSMakeRect(NSMaxX(cr), cr.origin.y, NSMaxX(_imgRect) - NSMaxX(cr), cr.size.height), NSCompositingOperationSourceOver);

    // Rule of thirds lines
    [[NSColor colorWithWhite:1 alpha:0.28] setStroke];
    NSBezierPath *grid = [NSBezierPath bezierPath];
    grid.lineWidth = 0.75;
    for (int i = 1; i <= 2; i++) {
        CGFloat gx = cr.origin.x + cr.size.width * i / 3.0;
        CGFloat gy = cr.origin.y + cr.size.height * i / 3.0;
        [grid moveToPoint:NSMakePoint(gx, cr.origin.y)];
        [grid lineToPoint:NSMakePoint(gx, NSMaxY(cr))];
        [grid moveToPoint:NSMakePoint(cr.origin.x, gy)];
        [grid lineToPoint:NSMakePoint(NSMaxX(cr), gy)];
    }
    [grid stroke];

    // Outer white frame
    [NSColor.whiteColor setStroke];
    NSBezierPath *frame = [NSBezierPath bezierPathWithRect:NSInsetRect(cr, 0.5, 0.5)];
    frame.lineWidth = 1.5;
    [frame stroke];

    // Corner handles
    CGFloat arm = MIN(18, MIN(cr.size.width, cr.size.height) * 0.35);
    NSBezierPath *corners = [NSBezierPath bezierPath];
    corners.lineWidth = 3.0;
    [corners moveToPoint:NSMakePoint(cr.origin.x, cr.origin.y + arm)];
    [corners lineToPoint:NSMakePoint(cr.origin.x, cr.origin.y)];
    [corners lineToPoint:NSMakePoint(cr.origin.x + arm, cr.origin.y)];
    [corners moveToPoint:NSMakePoint(NSMaxX(cr) - arm, cr.origin.y)];
    [corners lineToPoint:NSMakePoint(NSMaxX(cr), cr.origin.y)];
    [corners lineToPoint:NSMakePoint(NSMaxX(cr), cr.origin.y + arm)];
    [corners moveToPoint:NSMakePoint(cr.origin.x, NSMaxY(cr) - arm)];
    [corners lineToPoint:NSMakePoint(cr.origin.x, NSMaxY(cr))];
    [corners lineToPoint:NSMakePoint(cr.origin.x + arm, NSMaxY(cr))];
    [corners moveToPoint:NSMakePoint(NSMaxX(cr) - arm, NSMaxY(cr))];
    [corners lineToPoint:NSMakePoint(NSMaxX(cr), NSMaxY(cr))];
    [corners lineToPoint:NSMakePoint(NSMaxX(cr), NSMaxY(cr) - arm)];
    [corners stroke];
}

- (void)aspectChanged:(NSSegmentedControl *)seg {
    static const CGFloat ratios[5] = {0.0, 1.0, 4.0/3.0, 16.0/9.0, 3.0/2.0};
    _aspect = ratios[MIN(4, MAX(0, seg.selectedSegment))];
    if (_aspect > 0 && _imgRect.size.width > 0 && _imgRect.size.height > 0) {
        CGFloat imgAR = _imgRect.size.width / _imgRect.size.height;
        CGFloat normRatio = _aspect / imgAR; // desired normW / normH
        CGFloat cx = NSMidX(_cropNorm), cy = NSMidY(_cropNorm);
        CGFloat nw = _cropNorm.size.width, nh = nw / normRatio;
        if (nh > 1.0) { nh = 1.0; nw = nh * normRatio; }
        if (nw > 1.0) { nw = 1.0; nh = nw / normRatio; }
        CGFloat x = MAX(0, MIN(1.0 - nw, cx - nw / 2));
        CGFloat y = MAX(0, MIN(1.0 - nh, cy - nh / 2));
        _cropNorm = NSMakeRect(x, y, nw, nh);
        [self updateDimLabel];
        self.needsDisplay = YES;
    }
}

- (LPCropDrag)hitTestHandle:(NSPoint)pt {
    NSRect cr = [self cropViewRect];
    CGFloat hit = 14;
    BOOL nearL = fabs(pt.x - cr.origin.x) <= hit;
    BOOL nearR = fabs(pt.x - NSMaxX(cr)) <= hit;
    BOOL nearB = fabs(pt.y - cr.origin.y) <= hit;
    BOOL nearT = fabs(pt.y - NSMaxY(cr)) <= hit;
    if (nearL && nearT) return LPCropDragTL;
    if (nearR && nearT) return LPCropDragTR;
    if (nearL && nearB) return LPCropDragBL;
    if (nearR && nearB) return LPCropDragBR;
    if (nearL && pt.y >= cr.origin.y && pt.y <= NSMaxY(cr)) return LPCropDragL;
    if (nearR && pt.y >= cr.origin.y && pt.y <= NSMaxY(cr)) return LPCropDragR;
    if (nearT && pt.x >= cr.origin.x && pt.x <= NSMaxX(cr)) return LPCropDragT;
    if (nearB && pt.x >= cr.origin.x && pt.x <= NSMaxX(cr)) return LPCropDragB;
    if (NSPointInRect(pt, cr)) return LPCropDragMove;
    return LPCropDragNone;
}

- (void)mouseDown:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    _drag = [self hitTestHandle:pt];
    _dragStart = pt;
    _dragStartNorm = _cropNorm;
}

- (void)mouseDragged:(NSEvent *)event {
    if (_drag == LPCropDragNone || _imgRect.size.width <= 0 || _imgRect.size.height <= 0) return;
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    CGFloat dx = (pt.x - _dragStart.x) / _imgRect.size.width;
    CGFloat dy = (pt.y - _dragStart.y) / _imgRect.size.height;
    NSRect r = _dragStartNorm;
    CGFloat minN = 0.04;

    if (_drag == LPCropDragMove) {
        r.origin.x = MAX(0, MIN(1.0 - r.size.width, r.origin.x + dx));
        r.origin.y = MAX(0, MIN(1.0 - r.size.height, r.origin.y + dy));
    } else {
        CGFloat x0 = r.origin.x, y0 = r.origin.y, x1 = NSMaxX(r), y1 = NSMaxY(r);
        if (_drag == LPCropDragL || _drag == LPCropDragTL || _drag == LPCropDragBL) x0 = MAX(0, MIN(x1 - minN, x0 + dx));
        if (_drag == LPCropDragR || _drag == LPCropDragTR || _drag == LPCropDragBR) x1 = MIN(1, MAX(x0 + minN, x1 + dx));
        if (_drag == LPCropDragB || _drag == LPCropDragBL || _drag == LPCropDragBR) y0 = MAX(0, MIN(y1 - minN, y0 + dy));
        if (_drag == LPCropDragT || _drag == LPCropDragTL || _drag == LPCropDragTR) y1 = MIN(1, MAX(y0 + minN, y1 + dy));
        if (_aspect > 0) {
            CGFloat normRatio = _aspect / (_imgRect.size.width / _imgRect.size.height);
            CGFloat w = x1 - x0, h = y1 - y0;
            if (_drag == LPCropDragT || _drag == LPCropDragB) w = h * normRatio;
            else h = w / normRatio;
            if (x0 + w > 1.0) { w = 1.0 - x0; h = w / normRatio; }
            if (y0 + h > 1.0) { h = 1.0 - y0; w = h * normRatio; }
            if (_drag == LPCropDragL || _drag == LPCropDragTL || _drag == LPCropDragBL) x0 = MAX(0, x1 - w);
            else x1 = MIN(1, x0 + w);
            if (_drag == LPCropDragB || _drag == LPCropDragBL || _drag == LPCropDragBR) y0 = MAX(0, y1 - h);
            else y1 = MIN(1, y0 + h);
        }
        r = NSMakeRect(x0, y0, MAX(minN, x1 - x0), MAX(minN, y1 - y0));
    }
    _cropNorm = r;
    [self updateDimLabel];
    self.needsDisplay = YES;
}

- (void)mouseUp:(NSEvent *)event { _drag = LPCropDragNone; }

- (CGImageRef)createCroppedCGImage {
    if (!_sourceCG) return NULL;
    size_t pw = CGImageGetWidth(_sourceCG), ph = CGImageGetHeight(_sourceCG);
    // Convert AppKit bottom-left norm rect to CGImage top-left pixel rect
    CGFloat x = floor(_cropNorm.origin.x * pw);
    CGFloat w = MAX(1.0, round(_cropNorm.size.width * pw));
    CGFloat h = MAX(1.0, round(_cropNorm.size.height * ph));
    CGFloat y = floor((1.0 - NSMaxY(_cropNorm)) * ph);
    CGRect rect = CGRectIntersection(CGRectMake(x, y, w, h), CGRectMake(0, 0, pw, ph));
    if (CGRectIsEmpty(rect)) return NULL;
    return CGImageCreateWithImageInRect(_sourceCG, rect);
}

- (void)cancelCrop:(id)sender { if (_onFinish) _onFinish(NO); }

- (void)applyCrop:(id)sender {
    if (!_path.length || LPIsPhotoURI(_path)) return;
    CGImageRef cropped = [self createCroppedCGImage];
    if (!cropped) return;
    NSURL *url = [NSURL fileURLWithPath:_path];
    NSDictionary *props = nil;
    NSString *uti = nil;
    CGImageRef probe = LoadUprightCGImage(_path, 1.0, &props, &uti);
    if (probe) CGImageRelease(probe);
    if (!uti.length) uti = @"public.png";

    NSString *backup = MakeUndoBackup(url);
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *scratch = [fm URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask
                       appropriateForURL:url create:YES error:nil];
    BOOL ok = NO;
    if (scratch) {
        NSURL *temp = [scratch URLByAppendingPathComponent:url.lastPathComponent];
        if (WriteCGImageToURL(cropped, temp, uti, 0.94, props, NO)) {
            ok = [fm replaceItemAtURL:url withItemAtURL:temp backupItemName:nil options:0 resultingItemURL:nil error:nil];
        }
        [fm removeItemAtURL:scratch error:nil];
    }
    CGImageRelease(cropped);
    LPHost *target = _owner;
    if (ok && backup) {
        [target dispatchData:@"backup" data:LPEncodePaths(@[_path, backup, @"Undo Crop"]) number:0];
        LPRunOnHost(target, ^BOOL { LPToast(@"Cropped  ·  ⌘Z to undo"); return YES; });
    } else {
        if (backup) [fm removeItemAtPath:backup error:nil];
        LPRunOnHost(target, ^BOOL { LPToast(@"Couldn’t save crop"); return YES; });
    }
    if (_onFinish) _onFinish(ok);
}

- (void)saveCopy:(id)sender {
    CGImageRef cropped = [self createCroppedCGImage];
    if (!cropped) return;
    NSString *origName = LPIsPhotoURI(_path) ? LPPhotoTitle(_path, YES) : _path.lastPathComponent;
    NSString *stem = origName.stringByDeletingPathExtension;
    NSString *ext = origName.pathExtension.lowercaseString;
    NSString *uti = @"public.png";
    if ([ext isEqual:@"jpg"] || [ext isEqual:@"jpeg"]) uti = @"public.jpeg";
    else if ([ext isEqual:@"heic"]) uti = @"public.heic";
    else if ([ext isEqual:@"avif"]) uti = @"public.avif";
    else if ([ext isEqual:@"tif"] || [ext isEqual:@"tiff"]) uti = @"public.tiff";
    else ext = @"png";

    NSSavePanel *panel = NSSavePanel.savePanel;
    panel.nameFieldStringValue = [NSString stringWithFormat:@"%@-cropped.%@", stem, ext];
    if (!LPIsPhotoURI(_path)) panel.directoryURL = [NSURL fileURLWithPath:_path.stringByDeletingLastPathComponent];
    LPHost *target = _owner;
    [panel beginSheetModalForWindow:target.window completionHandler:^(NSModalResponse resp) {
        BOOL ok = NO;
        if (resp == NSModalResponseOK && panel.URL) {
            ok = WriteCGImageToURL(cropped, panel.URL, uti, 0.94, nil, NO);
            LPRunOnHost(target, ^BOOL {
                LPToast(ok ? [@"Saved " stringByAppendingString:panel.URL.lastPathComponent] : @"Couldn’t save crop");
                return YES;
            });
            if (ok) [target dispatch:@"changed" value:@"" number:0];
        }
        CGImageRelease(cropped);
        if (resp == NSModalResponseOK && self->_onFinish) self->_onFinish(ok);
    }];
}
@end

#pragma mark - Synchronized Side-by-Side Compare View

@interface LPCompareTile : NSScrollView
@property NSImageView *imgView;
@property NSTextField *badge;
@property NSString *path;
@property (copy) void (^onSync)(LPCompareTile *sender, CGFloat mag, NSPoint normCenter);
@end

@implementation LPCompareTile {
    BOOL _syncing;
    BOOL _dragging;
}
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.drawsBackground = NO;
        self.wantsLayer = YES;
        self.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.10].CGColor;
        self.layer.borderWidth = 0.5;
        self.allowsMagnification = YES;
        self.minMagnification = 0.05;
        self.maxMagnification = 16.0;
        self.hasHorizontalScroller = NO;
        self.hasVerticalScroller = NO;
        _imgView = [[NSImageView alloc] initWithFrame:self.bounds];
        _imgView.imageScaling = NSImageScaleAxesIndependently;
        _imgView.preferredImageDynamicRange = NSImageDynamicRangeHigh;
        self.documentView = _imgView;

        _badge = [NSTextField labelWithString:@""];
        _badge.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightMedium];
        _badge.textColor = NSColor.whiteColor;
        _badge.wantsLayer = YES;
        _badge.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.68].CGColor;
        _badge.layer.cornerRadius = 6;
        [self addSubview:_badge];
    }
    return self;
}

- (void)layout {
    [super layout];
    NSSize s = _badge.fittingSize;
    _badge.frame = NSMakeRect(10, NSMaxY(self.bounds) - 28, MIN(self.bounds.size.width - 20, s.width + 14), 20);
}

- (void)fitImage {
    NSSize img = _imgView.frame.size, box = self.contentSize;
    if (img.width <= 0 || img.height <= 0 || box.width <= 0 || box.height <= 0) return;
    CGFloat m = MIN(box.width / img.width, box.height / img.height);
    _syncing = YES;
    self.minMagnification = MIN(0.05, m);
    self.magnification = m;
    [self scrollToNormCenter:NSMakePoint(0.5, 0.5)];
    _syncing = NO;
}

- (NSPoint)currentNormCenter {
    NSRect vis = self.contentView.bounds;
    NSSize sz = _imgView.frame.size;
    if (sz.width <= 0 || sz.height <= 0) return NSMakePoint(0.5, 0.5);
    return NSMakePoint(NSMidX(vis) / sz.width, NSMidY(vis) / sz.height);
}

- (void)scrollToNormCenter:(NSPoint)nc {
    NSRect vis = self.contentView.bounds;
    NSSize sz = _imgView.frame.size;
    if (sz.width <= 0 || sz.height <= 0) return;
    NSPoint origin = NSMakePoint(nc.x * sz.width - vis.size.width / 2, nc.y * sz.height - vis.size.height / 2);
    vis.origin = origin;
    [self.contentView scrollToPoint:[self.contentView constrainBoundsRect:vis].origin];
    [self reflectScrolledClipView:self.contentView];
}

- (void)applySyncMag:(CGFloat)mag normCenter:(NSPoint)nc {
    _syncing = YES;
    self.magnification = MAX(self.minMagnification, MIN(self.maxMagnification, mag));
    [self scrollToNormCenter:nc];
    _syncing = NO;
}

- (void)notifySync {
    if (!_syncing && _onSync) _onSync(self, self.magnification, [self currentNormCenter]);
}

- (void)magnifyWithEvent:(NSEvent *)event {
    [super magnifyWithEvent:event];
    [self notifySync];
}

- (void)scrollWheel:(NSEvent *)event {
    if (!event.hasPreciseScrollingDeltas || (event.modifierFlags & NSEventModifierFlagCommand)) {
        if (event.momentumPhase || !event.scrollingDeltaY) return;
        double delta = event.scrollingDeltaY * (event.isDirectionInvertedFromDevice ? -1 : 1);
        double factor = exp(delta * (event.hasPreciseScrollingDeltas ? 0.008 : 0.14));
        NSPoint pt = [_imgView convertPoint:event.locationInWindow fromView:nil];
        [self setMagnification:MAX(self.minMagnification, MIN(self.maxMagnification, self.magnification * factor)) centeredAtPoint:pt];
        [self notifySync];
        return;
    }
    [super scrollWheel:event];
    [self notifySync];
}

- (void)mouseDown:(NSEvent *)event {
    if (event.clickCount == 2) {
        NSSize img = _imgView.frame.size, box = self.contentSize;
        CGFloat fitM = (img.width > 0 && img.height > 0) ? MIN(box.width / img.width, box.height / img.height) : 1.0;
        CGFloat target = (self.magnification > fitM * 1.15) ? fitM : MAX(1.0 / (self.window.backingScaleFactor ?: 2), fitM * 2.5);
        NSPoint pt = [_imgView convertPoint:event.locationInWindow fromView:nil];
        [self setMagnification:target centeredAtPoint:pt];
        [self notifySync];
        return;
    }
    _dragging = YES;
    [NSCursor.closedHandCursor push];
}

- (void)mouseDragged:(NSEvent *)event {
    if (!_dragging) return;
    NSRect r = self.contentView.bounds;
    r.origin.x -= event.deltaX / self.magnification;
    r.origin.y += event.deltaY / self.magnification;
    [self.contentView scrollToPoint:[self.contentView constrainBoundsRect:r].origin];
    [self reflectScrolledClipView:self.contentView];
    [self notifySync];
}

- (void)mouseUp:(NSEvent *)event {
    if (_dragging) { _dragging = NO; [NSCursor pop]; }
}
@end

@implementation LPCompareView {
    NSMutableArray<LPCompareTile *> *_tiles;
    NSView *_bar;
    BOOL _active;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        _tiles = [NSMutableArray array];
        _bar = [NSView new];
        _bar.wantsLayer = YES;
        _bar.layer.backgroundColor = [NSColor colorWithWhite:0.12 alpha:0.92].CGColor;
        _bar.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.16].CGColor;
        _bar.layer.borderWidth = 1;
        _bar.layer.cornerRadius = 15;

        NSButton *fitBtn = [NSButton buttonWithTitle:@"Fit" target:self action:@selector(hitFit:)];
        fitBtn.bordered = NO; fitBtn.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
        fitBtn.frame = NSMakeRect(10, 4, 40, 24);
        [_bar addSubview:fitBtn];

        NSButton *actualBtn = [NSButton buttonWithTitle:@"100%" target:self action:@selector(hitActual:)];
        actualBtn.bordered = NO; actualBtn.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
        actualBtn.frame = NSMakeRect(54, 4, 48, 24);
        [_bar addSubview:actualBtn];

        NSButton *exitBtn = [NSButton buttonWithTitle:@"Done (Esc)" target:self action:@selector(hitExit:)];
        exitBtn.bordered = NO; exitBtn.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
        exitBtn.contentTintColor = NSColor.controlAccentColor;
        exitBtn.frame = NSMakeRect(110, 4, 84, 24);
        [_bar addSubview:exitBtn];
        [self addSubview:_bar];
    }
    return self;
}

- (BOOL)active { return _active; }

- (void)showPaths:(NSArray<NSString *> *)paths images:(LPImages *)images {
    for (LPCompareTile *t in _tiles) [t removeFromSuperview];
    [_tiles removeAllObjects];
    NSUInteger count = MIN((NSUInteger)4, paths.count);
    _active = count >= 2;
    if (!_active) return;

    __weak LPCompareView *weakSelf = self;
    for (NSUInteger i = 0; i < count; i++) {
        NSString *p = paths[i];
        LPCompareTile *tile = [[LPCompareTile alloc] initWithFrame:NSZeroRect];
        tile.path = p;
        NSString *name = LPIsPhotoURI(p) ? LPPhotoTitle(p, YES) : p.lastPathComponent;
        tile.badge.stringValue = [NSString stringWithFormat:@" %@ ", name];
        tile.onSync = ^(LPCompareTile *sender, CGFloat mag, NSPoint nc) {
            LPCompareView *s = weakSelf;
            if (!s) return;
            for (LPCompareTile *other in s->_tiles) {
                if (other != sender) [other applySyncMag:mag normCenter:nc];
            }
        };
        [self addSubview:tile positioned:NSWindowBelow relativeTo:_bar];
        [_tiles addObject:tile];

        void (^apply)(LPImage *) = ^(LPImage *img) {
            if (!img.image) return;
            tile.imgView.image = img.image;
            tile.imgView.frame = (NSRect){NSZeroPoint, img.pixels};
            tile.badge.stringValue = [NSString stringWithFormat:@" %@  ·  %.0f × %.0f ", name, img.pixels.width, img.pixels.height];
            tile.needsLayout = YES;
            [tile fitImage];
        };
        LPImage *hit = [images cached:p full:YES];
        if (hit) apply(hit);
        else [images request:p full:YES priority:NSOperationQueuePriorityVeryHigh completion:apply];
    }
    self.needsLayout = YES;
}

- (void)closeCompare {
    _active = NO;
    for (LPCompareTile *t in _tiles) [t removeFromSuperview];
    [_tiles removeAllObjects];
}

- (void)adjustZoom:(NSString *)command {
    if (!_tiles.count) return;
    LPCompareTile *first = _tiles[0];
    if ([command isEqual:@"fit"]) {
        for (LPCompareTile *t in _tiles) [t fitImage];
        return;
    }
    CGFloat mag = first.magnification;
    if ([command isEqual:@"zoomIn"]) mag *= 1.4;
    else if ([command isEqual:@"zoomOut"]) mag /= 1.4;
    else if ([command isEqual:@"100"]) mag = 1.0 / (self.window.backingScaleFactor ?: 2.0);
    NSPoint nc = [first currentNormCenter];
    for (LPCompareTile *t in _tiles) [t applySyncMag:mag normCenter:nc];
}

- (void)hitFit:(id)s { [self adjustZoom:@"fit"]; }
- (void)hitActual:(id)s { [self adjustZoom:@"100"]; }
- (void)hitExit:(id)s { [_owner.pane endCompare]; }

- (void)layout {
    [super layout];
    NSRect b = self.bounds;
    NSUInteger n = _tiles.count;
    if (n == 2) {
        CGFloat w = floor(b.size.width / 2);
        _tiles[0].frame = NSMakeRect(0, 0, w, b.size.height);
        _tiles[1].frame = NSMakeRect(w, 0, b.size.width - w, b.size.height);
    } else if (n >= 3) {
        CGFloat w = floor(b.size.width / 2), h = floor(b.size.height / 2);
        _tiles[0].frame = NSMakeRect(0, h, w, b.size.height - h);
        _tiles[1].frame = NSMakeRect(w, h, b.size.width - w, b.size.height - h);
        _tiles[2].frame = NSMakeRect(0, 0, n == 3 ? b.size.width : w, h);
        if (n >= 4) _tiles[3].frame = NSMakeRect(w, 0, b.size.width - w, h);
    }
    for (LPCompareTile *t in _tiles) {
        if (t.imgView.image && t.magnification <= t.minMagnification + 0.001) [t fitImage];
    }
    _bar.frame = NSMakeRect(floor(NSMidX(b) - 102), 18, 204, 32);
}
@end

#pragma mark - Multi-Core Convert / Resize / Export Sheet

@interface LPConvertController : NSObject
@property (weak) LPHost *host;
@property NSArray<NSString *> *paths;
@property NSWindow *sheet;
@property NSPopUpButton *formatPop;
@property NSSlider *qualitySlider;
@property NSTextField *qualityLabel;
@property NSPopUpButton *resizePop;
@property NSButton *stripCheck;
@property NSButton *removeBgCheck;
@property NSPopUpButton *destPop;
@property NSURL *chosenFolder;
@property BOOL hasVideoOnly;
@end

@implementation LPConvertController
- (void)formatChanged:(id)sender {
    NSInteger idx = _formatPop.indexOfSelectedItem;
    if (_hasVideoOnly) {
        _qualitySlider.enabled = NO;
        _stripCheck.enabled = NO;
        _removeBgCheck.enabled = NO;
        return;
    }
    // 0=JPEG, 1=PNG, 2=HEIC, 3=AVIF, 4=TIFF, 5=PDF
    BOOL lossy = (idx == 0 || idx == 2 || idx == 3);
    BOOL alpha = (idx == 1 || idx == 2 || idx == 3 || idx == 4);
    _qualitySlider.enabled = lossy;
    _qualityLabel.textColor = lossy ? NSColor.labelColor : NSColor.tertiaryLabelColor;
    _removeBgCheck.enabled = alpha;
    if (!alpha) _removeBgCheck.state = NSControlStateValueOff;
}

- (void)qualityChanged:(id)sender {
    _qualityLabel.stringValue = [NSString stringWithFormat:@"%ld%%", (long)llround(_qualitySlider.doubleValue * 100)];
}

- (void)destChanged:(id)sender {
    if (_destPop.indexOfSelectedItem == 1) {
        NSOpenPanel *panel = NSOpenPanel.openPanel;
        panel.canChooseFiles = NO;
        panel.canChooseDirectories = YES;
        panel.canCreateDirectories = YES;
        panel.prompt = @"Choose Folder";
        NSString *lastDir = [NSUserDefaults.standardUserDefaults stringForKey:@"lastExportFolder"];
        if (lastDir.length && [NSFileManager.defaultManager fileExistsAtPath:lastDir])
            panel.directoryURL = [NSURL fileURLWithPath:lastDir];
        [panel beginSheetModalForWindow:_sheet completionHandler:^(NSModalResponse resp) {
            if (resp == NSModalResponseOK && panel.URL) {
                self.chosenFolder = panel.URL;
                [NSUserDefaults.standardUserDefaults setObject:panel.URL.path forKey:@"lastExportFolder"];
                [self.destPop itemAtIndex:1].title = [@"Folder: " stringByAppendingString:panel.URL.lastPathComponent];
            } else if (!self.chosenFolder) {
                [self.destPop selectItemAtIndex:0];
            }
        }];
    }
}

- (void)cancel:(id)sender {
    [_host.window endSheet:_sheet returnCode:NSModalResponseCancel];
}

- (void)runConvert:(id)sender {
    NSInteger fmtIdx = _formatPop.indexOfSelectedItem;
    double quality = _qualitySlider.doubleValue;
    NSInteger resizeIdx = _resizePop.indexOfSelectedItem;
    BOOL strip = (_stripCheck.state == NSControlStateValueOn);
    BOOL remBg = (_removeBgCheck.enabled && _removeBgCheck.state == NSControlStateValueOn);
    BOOL useFolder = (_destPop.indexOfSelectedItem == 1 && _chosenFolder != nil);
    NSURL *outFolder = _chosenFolder;
    LPHost *target = _host;
    NSArray<NSString *> *items = _paths;
    BOOL videoOnly = _hasVideoOnly;

    [_host.window endSheet:_sheet returnCode:NSModalResponseOK];

    if (videoOnly && items.count == 1) {
        [self convertSingleVideo:items[0] fmtIdx:fmtIdx outFolder:useFolder ? outFolder : nil target:target];
        return;
    }

    static NSString *const utis[6] = {@"public.jpeg", @"public.png", @"public.heic", @"public.avif", @"public.tiff", @"com.adobe.pdf"};
    static NSString *const exts[6] = {@"jpg", @"png", @"heic", @"avif", @"tiff", @"pdf"};
    NSString *uti = utis[MIN(5, MAX(0, fmtIdx))];
    NSString *ext = exts[MIN(5, MAX(0, fmtIdx))];

    size_t maxEdge = 0;
    double scalePct = 0.0;
    CGFloat svgScale = 1.0;
    switch (resizeIdx) {
        case 1: maxEdge = 2560; break;
        case 2: maxEdge = 1920; break;
        case 3: maxEdge = 1200; break;
        case 4: maxEdge = 800; break;
        case 5: scalePct = 0.5; break;
        case 6: svgScale = 2.0; break;
        case 7: svgScale = 4.0; break;
        default: break;
    }

    LPRunOnHost(target, ^BOOL {
        LPToast(items.count == 1 ? @"Converting…" : [NSString stringWithFormat:@"Converting %lu items…", (unsigned long)items.count]);
        return YES;
    });

    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        __block atomic_int okCount = 0;
        NSUInteger workers = MAX((NSUInteger)2, MIN((NSUInteger)8, NSProcessInfo.processInfo.activeProcessorCount));
        dispatch_semaphore_t sem = dispatch_semaphore_create((long)workers);
        dispatch_group_t grp = dispatch_group_create();
        dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);

        for (NSString *p in items) {
            if (LPIsVideoPath(p)) continue;
            dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
            dispatch_group_async(grp, q, ^{
                @autoreleasepool {
                    NSDictionary *props = nil;
                    CGImageRef raw = LoadUprightCGImage(p, svgScale, &props, nil);
                    if (raw) {
                        CGImageRef work = ResizeCGImage(raw, maxEdge, scalePct);
                        CGImageRelease(raw);
                        if (remBg && work) {
                            CGImageRef cut = RemoveBackgroundCGImage(work);
                            if (cut) { CGImageRelease(work); work = cut; }
                        }
                        if (work) {
                            NSString *origName = LPIsPhotoURI(p) ? LPPhotoTitle(p, YES) : p.lastPathComponent;
                            NSString *stem = origName.stringByDeletingPathExtension;
                            NSURL *dir = outFolder ?: (LPIsPhotoURI(p)
                                ? [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Desktop"]]
                                : [NSURL fileURLWithPath:p.stringByDeletingLastPathComponent]);
                            NSURL *dst = UniqueOutURL(dir, [NSString stringWithFormat:@"%@.%@", stem, ext]);
                            if (WriteCGImageToURL(work, dst, uti, quality, props, strip))
                                atomic_fetch_add(&okCount, 1);
                            CGImageRelease(work);
                        }
                    }
                }
                dispatch_semaphore_signal(sem);
            });
        }
        dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);
        double elapsed = CFAbsoluteTimeGetCurrent() - t0;
        int n = atomic_load(&okCount);
        dispatch_async(dispatch_get_main_queue(), ^{
            LPRunOnHost(target, ^BOOL {
                if (n > 0) {
                    LPToast([NSString stringWithFormat:@"Converted %d %@ in %.1fs", n, n == 1 ? @"image" : @"images", elapsed]);
                    [target dispatch:@"changed" value:@"" number:0];
                } else {
                    LPToast(@"Couldn’t convert selected items");
                }
                return YES;
            });
        });
    });
}

- (void)convertSingleVideo:(NSString *)path fmtIdx:(NSInteger)fmtIdx outFolder:(NSURL *)outFolder target:(LPHost *)target {
    if (LPIsPhotoURI(path) || LPIsMKVPath(path)) {
        LPRunOnHost(target, ^BOOL { LPToast(@"Video export supports MP4/MOV/M4V files on disk"); return YES; });
        return;
    }
    NSURL *src = [NSURL fileURLWithPath:path];
    NSURL *dir = outFolder ?: src.URLByDeletingLastPathComponent;
    NSString *stem = path.lastPathComponent.stringByDeletingPathExtension;
    if (fmtIdx == 2) {
        // Animated GIF export (up to 10s at 12fps, max 480px)
        LPRunOnHost(target, ^BOOL { LPToast(@"Exporting animated GIF…"); return YES; });
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                AVURLAsset *asset = [AVURLAsset URLAssetWithURL:src options:nil];
                double dur = MIN(10.0, CMTimeGetSeconds(asset.duration));
                if (dur <= 0) return;
                int fps = 12;
                int frames = MAX(1, (int)llround(dur * fps));
                AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
                gen.appliesPreferredTrackTransform = YES;
                gen.maximumSize = CGSizeMake(480, 480);
                gen.requestedTimeToleranceBefore = CMTimeMake(1, 30);
                gen.requestedTimeToleranceAfter = CMTimeMake(1, 30);
                NSURL *dst = UniqueOutURL(dir, [stem stringByAppendingString:@".gif"]);
                CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)dst,
                    (__bridge CFStringRef)@"com.compuserve.gif", (size_t)frames, NULL);
                if (!dest) return;
                CGImageDestinationSetProperties(dest, (__bridge CFDictionaryRef)@{
                    (__bridge id)kCGImagePropertyGIFDictionary: @{(__bridge id)kCGImagePropertyGIFLoopCount: @0}
                });
                NSDictionary *frameProps = @{
                    (__bridge id)kCGImagePropertyGIFDictionary: @{(__bridge id)kCGImagePropertyGIFDelayTime: @(1.0 / fps)}
                };
                for (int i = 0; i < frames; i++) {
                    CGImageRef cg = [gen copyCGImageAtTime:CMTimeMakeWithSeconds((double)i / fps, 600) actualTime:NULL error:nil];
                    if (cg) { CGImageDestinationAddImage(dest, cg, (__bridge CFDictionaryRef)frameProps); CGImageRelease(cg); }
                }
                BOOL ok = CGImageDestinationFinalize(dest);
                CFRelease(dest);
                dispatch_async(dispatch_get_main_queue(), ^{
                    LPRunOnHost(target, ^BOOL {
                        LPToast(ok ? [@"Exported " stringByAppendingString:dst.lastPathComponent] : @"Couldn’t export GIF");
                        if (ok) [target dispatch:@"changed" value:@"" number:0];
                        return YES;
                    });
                });
            }
        });
        return;
    }
    NSString *preset = (fmtIdx == 1) ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality;
    AVFileType ftype = (fmtIdx == 1) ? AVFileTypeQuickTimeMovie : AVFileTypeMPEG4;
    NSString *ext = (fmtIdx == 1) ? @"mov" : @"mp4";
    NSURL *dst = UniqueOutURL(dir, [NSString stringWithFormat:@"%@.%@", stem, ext]);
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:src options:nil];
    AVAssetExportSession *exp = [AVAssetExportSession exportSessionWithAsset:asset presetName:preset];
    if (!exp) { LPRunOnHost(target, ^BOOL { LPToast(@"Couldn’t export video"); return YES; }); return; }
    exp.outputURL = dst;
    exp.outputFileType = ftype;
    LPRunOnHost(target, ^BOOL { LPToast(@"Exporting video…"); return YES; });
    [exp exportAsynchronouslyWithCompletionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            BOOL ok = (exp.status == AVAssetExportSessionStatusCompleted);
            LPRunOnHost(target, ^BOOL {
                LPToast(ok ? [@"Exported " stringByAppendingString:dst.lastPathComponent] : @"Couldn’t export video");
                if (ok) [target dispatch:@"changed" value:@"" number:0];
                return YES;
            });
        });
    }];
}
@end

static LPConvertController *activeConvertCtrl;

void LPPresentConvertSheet(LPHost *target, NSArray<NSString *> *paths) {
    if (!paths.count) return;
    BOOL allVideo = YES, anyPhotos = NO;
    for (NSString *p in paths) {
        if (!LPIsVideoPath(p)) allVideo = NO;
        if (LPIsPhotoURI(p)) anyPhotos = YES;
    }

    LPConvertController *ctrl = [LPConvertController new];
    ctrl.host = target;
    ctrl.paths = paths;
    ctrl.hasVideoOnly = allVideo;
    activeConvertCtrl = ctrl;

    NSWindow *sheet = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 420, 310)
                                                  styleMask:NSWindowStyleMaskTitled
                                                    backing:NSBackingStoreBuffered defer:NO];
    ctrl.sheet = sheet;
    NSView *cv = sheet.contentView;

    NSTextField *hdr = [NSTextField labelWithString:@"Convert & Resize"];
    hdr.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    hdr.frame = NSMakeRect(20, 272, 380, 22);
    [cv addSubview:hdr];

    NSString *subText = paths.count == 1
        ? (LPIsPhotoURI(paths[0]) ? LPPhotoTitle(paths[0], YES) : paths[0].lastPathComponent)
        : [NSString stringWithFormat:@"%lu selected items", (unsigned long)paths.count];
    NSTextField *sub = [NSTextField labelWithString:subText];
    sub.font = [NSFont systemFontOfSize:12];
    sub.textColor = NSColor.secondaryLabelColor;
    sub.lineBreakMode = NSLineBreakByTruncatingMiddle;
    sub.frame = NSMakeRect(20, 250, 380, 18);
    [cv addSubview:sub];

    void (^addLabel)(NSString *, CGFloat) = ^(NSString *txt, CGFloat y) {
        NSTextField *l = [NSTextField labelWithString:txt];
        l.alignment = NSTextAlignmentRight;
        l.font = [NSFont systemFontOfSize:12.5];
        l.frame = NSMakeRect(20, y + 3, 96, 18);
        [cv addSubview:l];
    };

    addLabel(@"Format:", 212);
    NSPopUpButton *fmt = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(124, 210, 276, 26) pullsDown:NO];
    if (allVideo) [fmt addItemsWithTitles:@[@"MP4 (H.264)", @"MOV (HEVC)", @"Animated GIF (up to 10s)"]];
    else [fmt addItemsWithTitles:@[@"JPEG (.jpg)", @"PNG (.png)", @"HEIC (.heic)", @"AVIF (.avif)", @"TIFF (.tiff)", @"PDF (.pdf)"]];
    fmt.target = ctrl; fmt.action = @selector(formatChanged:);
    ctrl.formatPop = fmt;
    [cv addSubview:fmt];

    addLabel(@"Quality:", 176);
    NSSlider *qual = [NSSlider sliderWithValue:0.88 minValue:0.5 maxValue:1.0 target:ctrl action:@selector(qualityChanged:)];
    qual.frame = NSMakeRect(124, 176, 224, 22);
    ctrl.qualitySlider = qual;
    [cv addSubview:qual];
    NSTextField *qlbl = [NSTextField labelWithString:@"88%"];
    qlbl.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
    qlbl.alignment = NSTextAlignmentRight;
    qlbl.frame = NSMakeRect(354, 178, 46, 18);
    ctrl.qualityLabel = qlbl;
    [cv addSubview:qlbl];

    addLabel(@"Resize:", 140);
    NSPopUpButton *res = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(124, 138, 276, 26) pullsDown:NO];
    [res addItemsWithTitles:@[@"Original Size", @"Max 2560 px", @"Max 1920 px", @"Max 1200 px",
                              @"Max 800 px", @"50% Scale", @"2× Rasterize (SVG)", @"4× Rasterize (SVG)"]];
    res.enabled = !allVideo;
    ctrl.resizePop = res;
    [cv addSubview:res];

    NSButton *strip = [NSButton checkboxWithTitle:@"Strip EXIF & GPS metadata" target:nil action:nil];
    strip.frame = NSMakeRect(124, 108, 276, 20);
    ctrl.stripCheck = strip;
    [cv addSubview:strip];

    NSButton *remBg = [NSButton checkboxWithTitle:@"Remove background (Apple Vision)" target:nil action:nil];
    remBg.frame = NSMakeRect(124, 84, 276, 20);
    ctrl.removeBgCheck = remBg;
    [cv addSubview:remBg];

    addLabel(@"Save to:", 50);
    NSPopUpButton *dest = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(124, 48, 276, 26) pullsDown:NO];
    [dest addItemsWithTitles:@[anyPhotos ? @"Desktop" : @"Same folder as original", @"Choose folder…"]];
    dest.target = ctrl; dest.action = @selector(destChanged:);
    ctrl.destPop = dest;
    [cv addSubview:dest];

    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:ctrl action:@selector(cancel:)];
    cancel.frame = NSMakeRect(228, 14, 80, 28);
    cancel.keyEquivalent = @"\033";
    [cv addSubview:cancel];

    NSButton *go = [NSButton buttonWithTitle:@"Convert" target:ctrl action:@selector(runConvert:)];
    go.frame = NSMakeRect(316, 14, 84, 28);
    go.keyEquivalent = @"\r";
    go.bezelColor = NSColor.controlAccentColor;
    [cv addSubview:go];

    [ctrl formatChanged:nil];
    [target.window beginSheet:sheet completionHandler:^(NSModalResponse resp) { activeConvertCtrl = nil; }];
}

#pragma mark - Batch Rename Sheet

@interface LPBatchRenameController : NSObject <NSTextFieldDelegate>
@property (weak) LPHost *host;
@property NSArray<NSString *> *paths;
@property NSWindow *sheet;
@property NSSegmentedControl *modeSeg;
@property NSTextField *fieldA, *fieldB, *labelA, *labelB;
@property NSTextField *previewLabel;
@property NSButton *applyBtn;
@end

@implementation LPBatchRenameController
- (NSArray<NSString *> *)computeNewNames {
    NSInteger mode = _modeSeg.selectedSegment;
    NSString *a = _fieldA.stringValue ?: @"";
    NSString *b = _fieldB.stringValue ?: @"";
    NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:_paths.count];
    NSInteger start = MAX(0, b.integerValue);
    int pad = (_paths.count + (NSUInteger)start >= 1000) ? 4 : (_paths.count + (NSUInteger)start >= 100 ? 3 : 2);
    for (NSUInteger i = 0; i < _paths.count; i++) {
        NSString *name = _paths[i].lastPathComponent;
        NSString *stem = name.stringByDeletingPathExtension;
        NSString *ext = name.pathExtension;
        NSString *nextStem = stem;
        if (mode == 0) {
            NSString *base = a.length ? a : @"Photo";
            nextStem = [NSString stringWithFormat:@"%@-%0*ld", base, pad, (long)(start + (NSInteger)i)];
        } else if (mode == 1) {
            if (a.length) nextStem = [stem stringByReplacingOccurrencesOfString:a withString:b];
        } else {
            nextStem = [NSString stringWithFormat:@"%@%@%@", a, stem, b];
        }
        nextStem = [nextStem stringByReplacingOccurrencesOfString:@"/" withString:@"-"];
        NSString *full = ext.length ? [NSString stringWithFormat:@"%@.%@", nextStem, ext] : nextStem;
        [out addObject:full];
    }
    return out;
}

- (void)updatePreview {
    NSArray<NSString *> *next = [self computeNewNames];
    NSMutableString *lines = [NSMutableString string];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    BOOL collision = NO;
    for (NSUInteger i = 0; i < _paths.count; i++) {
        NSString *dst = [_paths[i].stringByDeletingLastPathComponent stringByAppendingPathComponent:next[i]];
        if ([seen containsObject:dst]) collision = YES;
        [seen addObject:dst];
        if (i < 6) {
            [lines appendFormat:@"%@  →  %@\n", _paths[i].lastPathComponent, next[i]];
        }
    }
    if (_paths.count > 6) [lines appendFormat:@"…and %lu more", (unsigned long)(_paths.count - 6)];
    if (collision) [lines appendString:@"\nWarning: duplicate destination names"];
    _previewLabel.stringValue = lines;
    _applyBtn.enabled = !collision;
}

- (void)modeChanged:(id)sender {
    NSInteger m = _modeSeg.selectedSegment;
    if (m == 0) {
        _labelA.stringValue = @"Base Name:"; _fieldA.placeholderString = @"Trip"; _fieldA.stringValue = @"Photo";
        _labelB.stringValue = @"Start At:";  _fieldB.placeholderString = @"1";    _fieldB.stringValue = @"1";
    } else if (m == 1) {
        _labelA.stringValue = @"Find:";    _fieldA.placeholderString = @"IMG_"; _fieldA.stringValue = @"";
        _labelB.stringValue = @"Replace:"; _fieldB.placeholderString = @"";     _fieldB.stringValue = @"";
    } else {
        _labelA.stringValue = @"Prefix:"; _fieldA.placeholderString = @"2026-"; _fieldA.stringValue = @"";
        _labelB.stringValue = @"Suffix:"; _fieldB.placeholderString = @"-edit"; _fieldB.stringValue = @"";
    }
    [self updatePreview];
}

- (void)controlTextDidChange:(NSNotification *)note { [self updatePreview]; }
- (void)cancel:(id)sender { [_host.window endSheet:_sheet returnCode:NSModalResponseCancel]; }

- (void)apply:(id)sender {
    NSArray<NSString *> *next = [self computeNewNames];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *temps = [NSMutableArray arrayWithCapacity:_paths.count];
    NSMutableArray<NSString *> *targets = [NSMutableArray arrayWithCapacity:_paths.count];
    NSMutableArray<NSString *> *originals = [NSMutableArray arrayWithCapacity:_paths.count];

    // Two-phase move avoids collisions when shifting/swapping names within the same folder.
    for (NSUInteger i = 0; i < _paths.count; i++) {
        NSString *oldP = _paths[i];
        NSString *newP = [oldP.stringByDeletingLastPathComponent stringByAppendingPathComponent:next[i]];
        if ([oldP isEqual:newP]) continue;
        NSString *tmpP = [oldP.stringByDeletingLastPathComponent stringByAppendingPathComponent:
                          [NSString stringWithFormat:@".redroom-ren-%@-%lu", NSUUID.UUID.UUIDString, (unsigned long)i]];
        if ([fm moveItemAtPath:oldP toPath:tmpP error:nil]) {
            [originals addObject:oldP];
            [temps addObject:tmpP];
            [targets addObject:newP];
        }
    }
    NSMutableArray<NSString *> *pairs = [NSMutableArray arrayWithCapacity:originals.count * 2];
    for (NSUInteger i = 0; i < originals.count; i++) {
        NSString *dst = targets[i];
        if ([fm fileExistsAtPath:dst]) {
            // Roll back this item if an unrelated file occupies the destination.
            [fm moveItemAtPath:temps[i] toPath:originals[i] error:nil];
            continue;
        }
        if ([fm moveItemAtPath:temps[i] toPath:dst error:nil]) {
            [pairs addObject:originals[i]];
            [pairs addObject:dst];
        } else {
            [fm moveItemAtPath:temps[i] toPath:originals[i] error:nil];
        }
    }
    LPHost *target = _host;
    [_host.window endSheet:_sheet returnCode:NSModalResponseOK];
    if (pairs.count >= 2) {
        [target dispatchData:@"renamed" data:LPEncodePaths(pairs) number:0];
        LPRunOnHost(target, ^BOOL {
            LPToast([NSString stringWithFormat:@"Renamed %lu files", (unsigned long)(pairs.count / 2)]);
            return YES;
        });
    }
}
@end

static LPBatchRenameController *activeRenameCtrl;

void LPPresentBatchRenameSheet(LPHost *target, NSArray<NSString *> *paths) {
    NSMutableArray<NSString *> *eligible = [NSMutableArray array];
    for (NSString *p in paths) if (LPCanModifyDiskFile(p)) [eligible addObject:p];
    if (eligible.count < 2) return;

    LPBatchRenameController *ctrl = [LPBatchRenameController new];
    ctrl.host = target;
    ctrl.paths = eligible;
    activeRenameCtrl = ctrl;

    NSWindow *sheet = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 460, 326)
                                                  styleMask:NSWindowStyleMaskTitled
                                                    backing:NSBackingStoreBuffered defer:NO];
    ctrl.sheet = sheet;
    NSView *cv = sheet.contentView;

    NSTextField *hdr = [NSTextField labelWithString:[NSString stringWithFormat:@"Batch Rename (%lu Files)", (unsigned long)eligible.count]];
    hdr.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    hdr.frame = NSMakeRect(20, 288, 420, 22);
    [cv addSubview:hdr];

    NSSegmentedControl *seg = [NSSegmentedControl segmentedControlWithLabels:@[@"Pattern", @"Find & Replace", @"Add Text"]
                                                                trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                      target:ctrl action:@selector(modeChanged:)];
    seg.selectedSegment = 0;
    seg.frame = NSMakeRect(20, 252, 420, 26);
    ctrl.modeSeg = seg;
    [cv addSubview:seg];

    NSTextField *la = [NSTextField labelWithString:@"Base Name:"];
    la.alignment = NSTextAlignmentRight; la.frame = NSMakeRect(20, 218, 92, 18);
    ctrl.labelA = la; [cv addSubview:la];
    NSTextField *fa = [[NSTextField alloc] initWithFrame:NSMakeRect(120, 215, 320, 24)];
    fa.delegate = ctrl; ctrl.fieldA = fa; [cv addSubview:fa];

    NSTextField *lb = [NSTextField labelWithString:@"Start At:"];
    lb.alignment = NSTextAlignmentRight; lb.frame = NSMakeRect(20, 184, 92, 18);
    ctrl.labelB = lb; [cv addSubview:lb];
    NSTextField *fb = [[NSTextField alloc] initWithFrame:NSMakeRect(120, 181, 320, 24)];
    fb.delegate = ctrl; ctrl.fieldB = fb; [cv addSubview:fb];

    NSBox *box = [[NSBox alloc] initWithFrame:NSMakeRect(20, 52, 420, 118)];
    box.title = @"Preview";
    NSTextField *prev = [NSTextField wrappingLabelWithString:@""];
    prev.font = [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    prev.textColor = NSColor.secondaryLabelColor;
    prev.frame = NSMakeRect(10, 6, 396, 92);
    ctrl.previewLabel = prev;
    [box.contentView addSubview:prev];
    [cv addSubview:box];

    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:ctrl action:@selector(cancel:)];
    cancel.frame = NSMakeRect(268, 14, 80, 28);
    cancel.keyEquivalent = @"\033";
    [cv addSubview:cancel];

    NSButton *go = [NSButton buttonWithTitle:@"Rename" target:ctrl action:@selector(apply:)];
    go.frame = NSMakeRect(356, 14, 84, 28);
    go.keyEquivalent = @"\r";
    go.bezelColor = NSColor.controlAccentColor;
    ctrl.applyBtn = go;
    [cv addSubview:go];

    [ctrl modeChanged:nil];
    [target.window beginSheet:sheet completionHandler:^(NSModalResponse resp) { activeRenameCtrl = nil; }];
}
