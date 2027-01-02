#import "Window.h"
#import <Vision/Vision.h>
#import <CoreImage/CoreImage.h>
#import <CoreMedia/CoreMedia.h>

static NSString *FormatByteSize(uint64_t bytes);
static uint64_t FileSizeOnDisk(NSString *path);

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

static NSString *FindCLITool(const char *name) {
    static const char *const dirs[] = {"/opt/homebrew/bin/", "/usr/local/bin/", "/usr/bin/"};
    char buf[128];
    for (size_t i = 0; i < 3; i++) {
        snprintf(buf, sizeof(buf), "%s%s", dirs[i], name);
        if (access(buf, X_OK) == 0) return LPS(buf);
    }
    return nil;
}

static BOOL RunToolSync(NSString *exe, NSArray<NSString *> *args) {
    if (!exe.length) return NO;
    NSTask *t = [NSTask new];
    t.executableURL = [NSURL fileURLWithPath:exe];
    t.arguments = args;
    t.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    t.standardError = NSFileHandle.fileHandleWithNullDevice;
    if (![t launchAndReturnError:nil]) return NO;
    [t waitUntilExit];
    return t.terminationStatus == 0;
}

static BOOL IsExternalImgUTI(NSString *uti) {
    return [uti isEqualToString:LPS("public.jpeg-xl")] || [uti isEqualToString:LPS("org.webmproject.webp")];
}

static NSData *EncodeExternalFromPNG(NSString *pngPath, NSString *uti, double quality, uint64_t targetBytes, BOOL stripMeta) {
    BOOL isJxl = [uti isEqualToString:LPS("public.jpeg-xl")];
    NSString *tool = FindCLITool(isJxl ? "cjxl" : "cwebp");
    if (!tool) return nil;
    NSString *outPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"redroom-enc-%@.%@", NSUUID.UUID.UUIDString, LPS(isJxl ? "jxl" : "webp")]];
    int q = (int)llround(MAX(1.0, MIN(100.0, quality * 100.0)));
    NSArray<NSString *> *args;
    if (isJxl) {
        args = @[pngPath, outPath, LPS("-q"), @(q).stringValue, LPS("-e"), LPS(targetBytes > 0 ? "5" : "7"), LPS("--quiet")];
    } else if (targetBytes > 0) {
        uint64_t safeTarget = MAX(1024ULL, (uint64_t)((double)targetBytes * 0.96));
        args = @[LPS("-quiet"), LPS("-metadata"), LPS(stripMeta ? "none" : "all"),
                 LPS("-size"), @(safeTarget).stringValue, LPS("-pass"), LPS("6"), pngPath, LPS("-o"), outPath];
    } else {
        args = @[LPS("-quiet"), LPS("-metadata"), LPS(stripMeta ? "none" : "all"),
                 LPS("-q"), @(q).stringValue, pngPath, LPS("-o"), outPath];
    }
    NSData *data = RunToolSync(tool, args) ? [NSData dataWithContentsOfFile:outPath] : nil;
    [NSFileManager.defaultManager removeItemAtPath:outPath error:nil];
    return data.length ? data : nil;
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
    if (!dest && IsExternalImgUTI(uti)) {
        NSURL *tmpPng = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
            [NSString stringWithFormat:@"redroom-src-%@.png", NSUUID.UUID.UUIDString]]];
        BOOL wrotePng = WriteCGImageToURL(cg, tmpPng, @"public.png", 1.0, metadata, stripMeta);
        NSData *enc = wrotePng ? EncodeExternalFromPNG(tmpPng.path, uti, quality, 0, stripMeta) : nil;
        [NSFileManager.defaultManager removeItemAtURL:tmpPng error:nil];
        return enc.length && [enc writeToURL:dstURL atomically:YES];
    }
    if (!dest) return NO;
    NSMutableDictionary *opts = [NSMutableDictionary dictionary];
    if ([uti isEqualToString:@"public.jpeg"] || [uti isEqualToString:@"public.heic"] ||
        [uti isEqualToString:@"public.avif"] || [uti isEqualToString:@"public.jpeg-2000"]) {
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

void LPPickScreenColor(LPHost *target) {
    NSColorSampler *sampler = [NSColorSampler new];
    [sampler showSamplerWithSelectionHandler:^(NSColor *selectedColor) {
        if (!selectedColor) return;
        NSColor *srgb = [selectedColor colorUsingColorSpace:NSColorSpace.sRGBColorSpace];
        if (!srgb) return;
        int r = (int)llround(MAX(0.0, MIN(1.0, srgb.redComponent)) * 255.0);
        int g = (int)llround(MAX(0.0, MIN(1.0, srgb.greenComponent)) * 255.0);
        int b = (int)llround(MAX(0.0, MIN(1.0, srgb.blueComponent)) * 255.0);
        NSString *hex = [NSString stringWithFormat:@"#%02X%02X%02X", r, g, b];
        NSPasteboard *pb = NSPasteboard.generalPasteboard;
        [pb clearContents];
        [pb setString:hex forType:NSPasteboardTypeString];
        LPHaptic(NSHapticFeedbackPatternGeneric);
        LPRunOnHost(target ?: host, ^BOOL {
            LPToastColor(srgb, [NSString stringWithFormat:@"%@  ·  rgb(%d, %d, %d)  ·  Copied", hex, r, g, b]);
            return YES;
        });
    }];
}

void LPOcrImage(LPHost *target, NSString *path) {
    if (!path.length || LPIsVideoPath(path)) return;
    LPToastCOnHost(target, "Recognizing text…");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            CGImageRef cg = LoadUprightCGImage(path, 2.0, nil, nil);
            if (!cg) {
                LPToastCOnHostMain(target, "Couldn’t read image");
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
                if (!lines.count) { LPToastCOnHost(target, "No text found"); return; }
                NSString *joined = [lines componentsJoinedByString:@"\n"];
                NSPasteboard *pb = NSPasteboard.generalPasteboard;
                [pb clearContents];
                [pb setString:joined forType:NSPasteboardTypeString];
                LPToastOnHost(target, lines.count == 1 ? @"Copied 1 line of text"
                              : [NSString stringWithFormat:@"Copied %lu lines of text", (unsigned long)lines.count]);
            });
        }
    });
}

void LPCopySubject(LPHost *target, NSString *path) {
    if (!path.length || LPIsVideoPath(path)) return;
    LPToastCOnHost(target, "Lifting subject…");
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
                if (!pngData.length) { LPToastCOnHost(target, "No foreground subject found"); return; }
                NSPasteboard *pb = NSPasteboard.generalPasteboard;
                [pb clearContents];
                [pb setData:pngData forType:NSPasteboardTypePNG];
                NSImage *img = [[NSImage alloc] initWithData:pngData];
                if (img.TIFFRepresentation) [pb setData:img.TIFFRepresentation forType:NSPasteboardTypeTIFF];
                LPToastCOnHost(target, "Copied subject (transparent PNG)");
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
        LPToastCOnHost(target, "No writable image files to strip");
        return;
    }
    if (eligible.count == 1) {
        NSString *p = eligible[0];
        NSURL *url = [NSURL fileURLWithPath:p];
        NSString *backup = MakeUndoBackup(url);
        BOOL ok = StripMetadataSingleFile(url);
        if (ok && backup) {
            [target dispatchData:@"backup" data:LPEncodePaths(@[p, backup, @"Undo Strip Metadata"]) number:0];
            LPToastCOnHost(target, "Stripped EXIF & GPS  ·  ⌘Z to undo");
        } else {
            if (backup) [NSFileManager.defaultManager removeItemAtPath:backup error:nil];
            LPToastCOnHost(target, ok ? "Stripped EXIF & GPS" : "Couldn’t strip metadata");
        }
        return;
    }
    LPToastOnHost(target, [NSString stringWithFormat:@"Stripping metadata from %lu items…", (unsigned long)eligible.count]);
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
            LPToastOnHost(target, [NSString stringWithFormat:@"Stripped EXIF & GPS from %d items", count]);
        });
    });
}

void LPSetWallpaper(LPHost *target, NSString *path) {
    if (!LPCanReadDiskFile(path) || LPIsVideoPath(path) || LPIsSVGPath(path)) return;
    NSURL *url = [NSURL fileURLWithPath:path];
    NSScreen *screen = target.window.screen ?: NSScreen.mainScreen;
    BOOL ok = [NSWorkspace.sharedWorkspace setDesktopImageURL:url forScreen:screen options:@{} error:nil];
    LPToastCOnHost(target, ok ? "Desktop wallpaper updated" : "Couldn’t set wallpaper");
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
        if (moved > 0) {
            NSString *verb = move ? @"Moved" : @"Copied";
            LPToastOnHost(target, moved == 1
                ? [NSString stringWithFormat:@"%@ to %@", verb, panel.URL.lastPathComponent]
                : [NSString stringWithFormat:@"%@ %lu items to %@", verb, (unsigned long)moved, panel.URL.lastPathComponent]);
            if (move) [target dispatch:@"changed" value:@"" number:0];
        } else {
            LPToastCOnHost(target, move ? "Couldn’t move files" : "Couldn’t copy files");
        }
    }];
}

#pragma mark - Interactive Quick Crop Overlay

typedef NS_ENUM(NSInteger, LPCropDrag) {
    LPCropDragNone = 0,
    LPCropDragMove,
    LPCropDragTL, LPCropDragTR, LPCropDragBL, LPCropDragBR,
    LPCropDragL, LPCropDragR, LPCropDragT, LPCropDragB,
};

LP_DIRECT_MEMBERS
@interface LPCropView ()
- (NSRect)computeImageRect;
- (NSRect)cropViewRect;
- (void)updateDimLabel;
- (LPCropDrag)hitTestHandle:(NSPoint)pt;
- (CGImageRef)createCroppedCGImage CF_RETURNS_RETAINED;
@end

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
        _aspectSeg.toolTip = LPS("Crop aspect ratio");
        [_bar addSubview:_aspectSeg];

        _dimLabel = [NSTextField labelWithString:@""];
        _dimLabel.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightMedium];
        _dimLabel.textColor = NSColor.secondaryLabelColor;
        _dimLabel.alignment = NSTextAlignmentCenter;
        [_bar addSubview:_dimLabel];

        _cancelBtn = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancelCrop:)];
        _cancelBtn.controlSize = NSControlSizeSmall;
        _cancelBtn.keyEquivalent = @"\033";
        _cancelBtn.toolTip = LPS("Cancel crop (Esc)");
        [_bar addSubview:_cancelBtn];

        _saveCopyBtn = [NSButton buttonWithTitle:@"Save Copy…" target:self action:@selector(saveCopy:)];
        _saveCopyBtn.controlSize = NSControlSizeSmall;
        _saveCopyBtn.toolTip = LPS("Save cropped image as a new file");
        [_bar addSubview:_saveCopyBtn];

        _applyBtn = [NSButton buttonWithTitle:@"Apply" target:self action:@selector(applyCrop:)];
        _applyBtn.controlSize = NSControlSizeSmall;
        _applyBtn.bezelColor = NSColor.controlAccentColor;
        _applyBtn.keyEquivalent = @"\r";
        _applyBtn.toolTip = LPS("Apply crop in place (Return · ⌘Z to undo)");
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
        LPToastCOnHost(target, "Cropped  ·  ⌘Z to undo");
    } else {
        if (backup) [fm removeItemAtPath:backup error:nil];
        LPToastCOnHost(target, "Couldn’t save crop");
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
            if (ok) {
                [target dispatch:@"changed" value:@"" number:0];
                LPShowExportResultChip(target, panel.URL, [@"Saved " stringByAppendingString:panel.URL.lastPathComponent]);
            } else {
                LPToastCOnHost(target, "Couldn’t save crop");
            }
        }
        CGImageRelease(cropped);
        if (resp == NSModalResponseOK && self->_onFinish) self->_onFinish(ok);
    }];
}
@end

#pragma mark - Synchronized Side-by-Side Compare View

LP_DIRECT_MEMBERS
@interface LPCompareTile : NSScrollView
@property (nonatomic) NSImageView *imgView;
@property (nonatomic) NSString *path;
@property (nonatomic, copy) void (^onSync)(LPCompareTile *sender, CGFloat mag, NSPoint normCenter);
- (void)fitImage;
- (NSPoint)currentNormCenter;
- (void)scrollToNormCenter:(NSPoint)nc;
- (void)applySyncMag:(CGFloat)mag normCenter:(NSPoint)nc;
- (void)notifySync;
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
    }
    return self;
}

- (NSMenu *)menuForEvent:(NSEvent *)event {
    if ([self.superview isKindOfClass:LPCompareView.class]) return [self.superview menuForEvent:event];
    return LPContextMenu(_path);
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

typedef NS_ENUM(NSInteger, LPSplitDrag) {
    LPSplitDragNone = 0,
    LPSplitDragX,
    LPSplitDragY,
    LPSplitDragBoth,
};

LP_DIRECT_MEMBERS
@interface LPCompareView ()
- (NSInteger)tileIndexAtPoint:(NSPoint)pt;
- (LPSplitDrag)hitTestDividerAtPoint:(NSPoint)pt;
- (void)setHoveredTile:(NSInteger)idx;
- (void)showBarTemporarily;
- (void)scheduleBarHideAfter:(NSTimeInterval)delay;
- (void)soloTileAtIndex:(NSUInteger)idx;
- (void)popOutTileAtIndex:(NSUInteger)idx;
@end

@implementation LPCompareView {
    NSMutableArray<NSString *> *_paths;
    NSMutableArray<NSView *> *_tiles;
    NSMutableArray<NSTextField *> *_badges;
    NSMutableArray<NSView *> *_controls;
    NSMutableArray<LPVideoHostView *> *_videoTiles;
    NSView *_vLine;
    NSView *_hLine;
    NSView *_bar;
    NSButton *_playAllBtn;
    NSButton *_syncBtn;
    NSButton *_fitBtn;
    NSButton *_actualBtn;
    NSButton *_exitBtn;
    CGFloat _splitX;
    CGFloat _splitY;
    LPSplitDrag _dragMode;
    NSInteger _hoveredTile;
    BOOL _cursorInBar;
    NSTimer *_hideBarTimer;
    BOOL _active;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        _paths = [NSMutableArray array];
        _tiles = [NSMutableArray array];
        _badges = [NSMutableArray array];
        _controls = [NSMutableArray array];
        _videoTiles = [NSMutableArray array];
        _splitX = 0.5;
        _splitY = 0.5;
        _hoveredTile = -1;

        _vLine = [NSView new];
        _vLine.wantsLayer = YES;
        _vLine.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:0.18].CGColor;
        _vLine.hidden = YES;
        [self addSubview:_vLine];

        _hLine = [NSView new];
        _hLine.wantsLayer = YES;
        _hLine.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:0.18].CGColor;
        _hLine.hidden = YES;
        [self addSubview:_hLine];

        _bar = [NSView new];
        _bar.wantsLayer = YES;
        _bar.layer.backgroundColor = [NSColor colorWithWhite:0.12 alpha:0.92].CGColor;
        _bar.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.16].CGColor;
        _bar.layer.borderWidth = 1;
        _bar.layer.cornerRadius = 15;

        _playAllBtn = [NSButton buttonWithTitle:@"Pause All" target:self action:@selector(hitPlayAll:)];
        _playAllBtn.bordered = NO; _playAllBtn.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
        _playAllBtn.toolTip = LPS("Play or pause all videos (Space)");
        [_bar addSubview:_playAllBtn];

        _syncBtn = [NSButton buttonWithTitle:@"Sync" target:self action:@selector(hitSync:)];
        _syncBtn.bordered = NO; _syncBtn.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
        _syncBtn.toolTip = LPS("Sync all videos to the first tile’s timestamp (S)");
        [_bar addSubview:_syncBtn];

        _fitBtn = [NSButton buttonWithTitle:@"Fit" target:self action:@selector(hitFit:)];
        _fitBtn.bordered = NO; _fitBtn.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
        _fitBtn.toolTip = LPS("Fit all tiles to view (⌘0)");
        [_bar addSubview:_fitBtn];

        _actualBtn = [NSButton buttonWithTitle:@"100%" target:self action:@selector(hitActual:)];
        _actualBtn.bordered = NO; _actualBtn.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
        _actualBtn.toolTip = LPS("Zoom all tiles to 100% actual size (⌘1)");
        [_bar addSubview:_actualBtn];

        _exitBtn = [NSButton buttonWithTitle:@"Done (Esc)" target:self action:@selector(hitExit:)];
        _exitBtn.bordered = NO; _exitBtn.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
        _exitBtn.contentTintColor = NSColor.controlAccentColor;
        _exitBtn.toolTip = LPS("Exit split view (Esc)");
        [_bar addSubview:_exitBtn];
        [self addSubview:_bar];

        [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
            options:NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved |
                    NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect owner:self userInfo:nil]];
    }
    return self;
}

- (BOOL)active { return _active; }
- (NSUInteger)tileCount { return _tiles.count; }

static NSView *MakeTileControlPill(id target, NSInteger idx) {
    NSView *pill = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 84, 26)];
    pill.wantsLayer = YES;
    pill.layer.backgroundColor = [NSColor colorWithWhite:0.08 alpha:0.76].CGColor;
    pill.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.16].CGColor;
    pill.layer.borderWidth = 0.5;
    pill.layer.cornerRadius = 13;
    pill.alphaValue = 0.0;
    static const char *const syms[3] = {"macwindow.badge.plus", "arrow.up.left.and.arrow.down.right", "xmark"};
    static const char *const tips[3] = {"Pop out to new window", "Keep only this", "Close pane"};
    for (int k = 0; k < 3; k++) {
        NSButton *b = [NSButton buttonWithImage:LPSymbol(LPS(syms[k])) target:target action:@selector(hitTileAction:)];
        b.bordered = NO;
        b.refusesFirstResponder = YES;
        b.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:11 weight:NSFontWeightSemibold];
        b.contentTintColor = (k == 2) ? [NSColor colorWithRed:1.0 green:0.42 blue:0.44 alpha:1.0] : NSColor.whiteColor;
        b.toolTip = LPS(tips[k]);
        [b setAccessibilityLabel:b.toolTip];
        b.tag = idx * 3 + k;
        b.frame = NSMakeRect(4 + k * 26, 1, 24, 24);
        [pill addSubview:b];
    }
    return pill;
}

- (void)showPaths:(NSArray<NSString *> *)paths images:(LPImages *)images {
    [self closeCompare];
    NSUInteger count = MIN((NSUInteger)4, paths.count);
    _active = count >= 2;
    if (!_active) return;
    _splitX = 0.5;
    _splitY = 0.5;
    _hoveredTile = -1;

    __weak LPCompareView *weakSelf = self;
    for (NSUInteger i = 0; i < count; i++) {
        NSString *p = paths[i];
        NSString *name = LPIsPhotoURI(p) ? LPPhotoTitle(p, YES) : p.lastPathComponent;
        [_paths addObject:p];
        NSTextField *badge = [NSTextField labelWithString:[NSString stringWithFormat:@" %@ ", name]];
        badge.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightMedium];
        badge.textColor = NSColor.whiteColor;
        badge.lineBreakMode = NSLineBreakByTruncatingMiddle;
        badge.wantsLayer = YES;
        badge.layer.backgroundColor = [NSColor colorWithWhite:0.08 alpha:0.76].CGColor;
        badge.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.14].CGColor;
        badge.layer.borderWidth = 0.5;
        badge.layer.cornerRadius = 6;
        badge.alphaValue = 0.0;
        NSView *ctrl = MakeTileControlPill(self, (NSInteger)i);
        if (LPIsVideoPath(p)) {
            LPVideoHostView *vh = [[LPVideoHostView alloc] initWithFrame:NSZeroRect];
            vh.wantsLayer = YES;
            vh.compactMode = YES;
            vh.startMuted = (_videoTiles.count > 0);
            [self addSubview:vh positioned:NSWindowBelow relativeTo:_vLine];
            [self addSubview:badge positioned:NSWindowBelow relativeTo:_bar];
            [self addSubview:ctrl positioned:NSWindowBelow relativeTo:_bar];
            [_tiles addObject:vh];
            [_badges addObject:badge];
            [_controls addObject:ctrl];
            [_videoTiles addObject:vh];
            [vh openPath:p];
            continue;
        }
        LPCompareTile *tile = [[LPCompareTile alloc] initWithFrame:NSZeroRect];
        tile.path = p;
        tile.onSync = ^(LPCompareTile *sender, CGFloat mag, NSPoint nc) {
            LPCompareView *s = weakSelf;
            if (!s) return;
            for (NSView *other in s->_tiles) {
                if (other != sender && [other isKindOfClass:LPCompareTile.class]) {
                    [(LPCompareTile *)other applySyncMag:mag normCenter:nc];
                }
            }
        };
        [self addSubview:tile positioned:NSWindowBelow relativeTo:_vLine];
        [self addSubview:badge positioned:NSWindowBelow relativeTo:_bar];
        [self addSubview:ctrl positioned:NSWindowBelow relativeTo:_bar];
        [_tiles addObject:tile];
        [_badges addObject:badge];
        [_controls addObject:ctrl];

        void (^apply)(LPImage *) = ^(LPImage *img) {
            if (!img.image) return;
            tile.imgView.image = img.image;
            tile.imgView.frame = (NSRect){NSZeroPoint, img.pixels};
            badge.stringValue = [NSString stringWithFormat:@" %@  ·  %.0f × %.0f ", name, img.pixels.width, img.pixels.height];
            weakSelf.needsLayout = YES;
            [tile fitImage];
        };
        LPImage *hit = [images cached:p full:YES];
        if (hit) apply(hit);
        else [images request:p full:YES priority:NSOperationQueuePriorityVeryHigh completion:apply];
    }
    _playAllBtn.title = @"Pause All";
    _bar.alphaValue = 1.0;
    [self scheduleBarHideAfter:1.1];
    self.needsLayout = YES;
}

- (void)closeCompare {
    _active = NO;
    [_hideBarTimer invalidate]; _hideBarTimer = nil;
    _hoveredTile = -1;
    _dragMode = LPSplitDragNone;
    for (LPVideoHostView *vh in _videoTiles) [vh stop];
    [_videoTiles removeAllObjects];
    for (NSTextField *b in _badges) [b removeFromSuperview];
    [_badges removeAllObjects];
    for (NSView *c in _controls) [c removeFromSuperview];
    [_controls removeAllObjects];
    [_paths removeAllObjects];
    for (NSView *t in _tiles) [t removeFromSuperview];
    [_tiles removeAllObjects];
    _vLine.hidden = YES;
    _hLine.hidden = YES;
}

- (void)openSinglePath:(NSString *)path onOwner:(LPHost *)owner {
    if (!path.length || !owner) return;
    if ([owner.order containsObject:path]) {
        [owner dispatch:@"select" value:path number:0];
    } else if (LPIsVideoPath(path)) {
        owner.window.title = LPIsPhotoURI(path) ? LPPhotoTitle(path, YES) : path.lastPathComponent;
        [owner.pane.canvas showVideo:path];
    } else if (!LPIsPhotoURI(path)) {
        [owner openURLs:@[[NSURL fileURLWithPath:path]]];
    }
}

- (void)closeTileAtIndex:(NSUInteger)idx {
    if (idx >= _tiles.count) return;
    NSView *t = _tiles[idx];
    if ([t isKindOfClass:LPVideoHostView.class]) {
        LPVideoHostView *vh = (LPVideoHostView *)t;
        [vh stop];
        [_videoTiles removeObjectIdenticalTo:vh];
    }
    [t removeFromSuperview];
    [_badges[idx] removeFromSuperview];
    [_controls[idx] removeFromSuperview];
    [_tiles removeObjectAtIndex:idx];
    [_badges removeObjectAtIndex:idx];
    [_controls removeObjectAtIndex:idx];
    [_paths removeObjectAtIndex:idx];
    if (_tiles.count <= 1) {
        NSString *remaining = _paths.firstObject;
        LPHost *owner = _owner;
        [owner.pane endCompare];
        [self openSinglePath:remaining onOwner:owner];
        return;
    }
    // Re-tag remaining hover control pills so indices stay accurate
    for (NSUInteger i = 0; i < _controls.count; i++) {
        NSArray<NSView *> *btns = _controls[i].subviews;
        for (NSUInteger k = 0; k < btns.count; k++) {
            if ([btns[k] isKindOfClass:NSControl.class]) ((NSControl *)btns[k]).tag = (NSInteger)(i * 3 + k);
        }
    }
    _hoveredTile = -1;
    self.needsLayout = YES;
}

- (void)soloTileAtIndex:(NSUInteger)idx {
    if (idx >= _paths.count) return;
    NSString *keep = _paths[idx];
    LPHost *owner = _owner;
    [owner.pane endCompare];
    [self openSinglePath:keep onOwner:owner];
}

- (void)popOutTileAtIndex:(NSUInteger)idx {
    if (idx >= _paths.count) return;
    NSString *p = _paths[idx];
    uint64_t h = redroom_new_viewer();
    if (h) {
        LPHost *w = [appDelegate spawnWindowWithHandle:h ownsHandle:YES cascade:YES];
        if (LPIsPhotoURI(p)) [w dispatch:@"photos" value:p number:0];
        else [w openURLs:@[[NSURL fileURLWithPath:p]]];
    }
    [self closeTileAtIndex:idx];
}

- (void)hitTileAction:(NSButton *)sender {
    NSInteger idx = sender.tag / 3, act = sender.tag % 3;
    if (act == 0) [self popOutTileAtIndex:(NSUInteger)idx];
    else if (act == 1) [self soloTileAtIndex:(NSUInteger)idx];
    else if (act == 2) [self closeTileAtIndex:(NSUInteger)idx];
}

- (void)hitSplitMenu:(NSMenuItem *)sender {
    NSUInteger idx = [sender.representedObject unsignedIntegerValue];
    if (sender.tag == 1) [self closeTileAtIndex:idx];
    else if (sender.tag == 2) [self soloTileAtIndex:idx];
    else if (sender.tag == 3) [self popOutTileAtIndex:idx];
    else if (sender.tag == 4) { _splitX = 0.5; _splitY = 0.5; self.needsLayout = YES; }
}

- (NSInteger)tileIndexAtPoint:(NSPoint)pt {
    for (NSUInteger i = 0; i < _tiles.count; i++) {
        if (NSPointInRect(pt, _tiles[i].frame)) return (NSInteger)i;
    }
    return -1;
}

- (LPSplitDrag)hitTestDividerAtPoint:(NSPoint)pt {
    NSUInteger n = _tiles.count;
    if (n < 2) return LPSplitDragNone;
    NSRect b = self.bounds;
    CGFloat xSplit = floor(b.size.width * _splitX);
    CGFloat ySplit = floor(b.size.height * _splitY);
    BOOL nearX = fabs(pt.x - xSplit) <= 6.0 && (n != 3 || pt.y >= ySplit - 6.0);
    BOOL nearY = (n >= 3) && fabs(pt.y - ySplit) <= 6.0;
    if (nearX && nearY && n == 4) return LPSplitDragBoth;
    if (nearX) return LPSplitDragX;
    if (nearY) return LPSplitDragY;
    return LPSplitDragNone;
}

- (void)setHoveredTile:(NSInteger)idx {
    if (_hoveredTile == idx) return;
    _hoveredTile = idx;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = (idx >= 0) ? 0.10 : 0.14;
        for (NSUInteger i = 0; i < self->_badges.count; i++) {
            CGFloat a = ((NSInteger)i == idx) ? 1.0 : 0.0;
            self->_badges[i].animator.alphaValue = a;
            if (i < self->_controls.count) self->_controls[i].animator.alphaValue = a;
        }
    } completionHandler:nil];
}

- (void)scheduleBarHideAfter:(NSTimeInterval)delay {
    [_hideBarTimer invalidate]; _hideBarTimer = nil;
    if (_cursorInBar || _dragMode != LPSplitDragNone) return;
    __weak LPCompareView *weakSelf = self;
    _hideBarTimer = [NSTimer scheduledTimerWithTimeInterval:delay repeats:NO block:^(NSTimer *t) {
        LPCompareView *s = weakSelf;
        if (!s || s->_cursorInBar || s->_dragMode != LPSplitDragNone) return;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.14;
            s->_bar.animator.alphaValue = 0.0;
        } completionHandler:nil];
    }];
}

- (void)showBarTemporarily {
    if (_bar.alphaValue < 0.99) {
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.09;
            self->_bar.animator.alphaValue = 1.0;
        } completionHandler:nil];
    }
    [self scheduleBarHideAfter:0.85];
}

- (NSView *)hitTest:(NSPoint)point {
    NSPoint pt = [self convertPoint:point fromView:self.superview];
    if (_active && !NSPointInRect(pt, _bar.frame) && [self hitTestDividerAtPoint:pt] != LPSplitDragNone) {
        return self;
    }
    return [super hitTest:point];
}

- (void)mouseEntered:(NSEvent *)event { [self mouseMoved:event]; }

- (void)mouseMoved:(NSEvent *)event {
    if (!_active) return;
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    _cursorInBar = NSPointInRect(pt, NSInsetRect(_bar.frame, -8, -8));
    LPSplitDrag div = _cursorInBar ? LPSplitDragNone : [self hitTestDividerAtPoint:pt];
    _vLine.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:(div == LPSplitDragX || div == LPSplitDragBoth) ? 0.55 : 0.18].CGColor;
    _hLine.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:(div == LPSplitDragY || div == LPSplitDragBoth) ? 0.55 : 0.18].CGColor;
    if (div == LPSplitDragX) [NSCursor.resizeLeftRightCursor set];
    else if (div == LPSplitDragY) [NSCursor.resizeUpDownCursor set];
    else if (div == LPSplitDragBoth) [NSCursor.crosshairCursor set];
    else [NSCursor.arrowCursor set];
    [self setHoveredTile:[self tileIndexAtPoint:pt]];
    [self showBarTemporarily];
}

- (void)mouseExited:(NSEvent *)event {
    _cursorInBar = NO;
    _vLine.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:0.18].CGColor;
    _hLine.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:0.18].CGColor;
    if (_dragMode == LPSplitDragNone) [NSCursor.arrowCursor set];
    [self setHoveredTile:-1];
    [self scheduleBarHideAfter:0.16];
}

- (void)mouseDown:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    LPSplitDrag div = [self hitTestDividerAtPoint:pt];
    if (div != LPSplitDragNone) {
        if (event.clickCount == 2) {
            _splitX = 0.5; _splitY = 0.5;
            self.needsLayout = YES;
            return;
        }
        _dragMode = div;
        return;
    }
    [super mouseDown:event];
}

- (void)mouseDragged:(NSEvent *)event {
    if (_dragMode == LPSplitDragNone) { [super mouseDragged:event]; return; }
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    NSRect b = self.bounds;
    if ((_dragMode == LPSplitDragX || _dragMode == LPSplitDragBoth) && b.size.width > 100) {
        CGFloat rawX = MAX(0.18, MIN(0.82, pt.x / b.size.width));
        BOOL wasCenter = fabs(_splitX - 0.5) < 0.001;
        if (fabs(rawX - 0.5) < 0.015) {
            rawX = 0.5;
            if (!wasCenter) LPHaptic(NSHapticFeedbackPatternAlignment);
        }
        _splitX = rawX;
    }
    if ((_dragMode == LPSplitDragY || _dragMode == LPSplitDragBoth) && b.size.height > 100) {
        CGFloat rawY = MAX(0.18, MIN(0.82, pt.y / b.size.height));
        BOOL wasCenter = fabs(_splitY - 0.5) < 0.001;
        if (fabs(rawY - 0.5) < 0.015) {
            rawY = 0.5;
            if (!wasCenter) LPHaptic(NSHapticFeedbackPatternAlignment);
        }
        _splitY = rawY;
    }
    self.needsLayout = YES;
}

- (void)mouseUp:(NSEvent *)event {
    if (_dragMode != LPSplitDragNone) {
        _dragMode = LPSplitDragNone;
        [self scheduleBarHideAfter:1.1];
        return;
    }
    [super mouseUp:event];
}

- (NSMenu *)menuForEvent:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    NSInteger idx = [self tileIndexAtPoint:pt];
    if (idx < 0 || (NSUInteger)idx >= _paths.count) return nil;
    NSMenu *menu = [NSMenu new];
    static const struct { const char *title; const char *sym; NSInteger tag; } items[] = {
        {"Close This Pane", "xmark", 1},
        {"Keep Only This", "arrow.up.left.and.arrow.down.right", 2},
        {"Pop Out to New Window", "macwindow.badge.plus", 3},
    };
    for (int k = 0; k < 3; k++) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:LPS(items[k].title) action:@selector(hitSplitMenu:) keyEquivalent:@""];
        it.target = self;
        it.tag = items[k].tag;
        it.representedObject = @((NSUInteger)idx);
        it.image = LPSymbol(LPS(items[k].sym));
        [menu addItem:it];
    }
    if (fabs(_splitX - 0.5) > 0.01 || fabs(_splitY - 0.5) > 0.01) {
        NSMenuItem *rst = [[NSMenuItem alloc] initWithTitle:LPS("Reset Split Sizes") action:@selector(hitSplitMenu:) keyEquivalent:@""];
        rst.target = self;
        rst.tag = 4;
        rst.representedObject = @((NSUInteger)idx);
        rst.image = LPSymbol(LPS("rectangle.split.2x1"));
        [menu addItem:rst];
    }
    NSMenu *fileMenu = LPContextMenu(_paths[(NSUInteger)idx]);
    if (fileMenu.numberOfItems > 0) {
        [menu addItem:NSMenuItem.separatorItem];
        for (NSMenuItem *fi in [fileMenu.itemArray copy]) {
            [fileMenu removeItem:fi];
            [menu addItem:fi];
        }
    }
    return menu;
}

- (void)adjustZoom:(NSString *)command {
    if (!_tiles.count) return;
    LPCompareTile *firstImg = nil;
    for (NSView *t in _tiles) {
        if ([t isKindOfClass:LPCompareTile.class]) { firstImg = (LPCompareTile *)t; break; }
    }
    if (firstImg) {
        if ([command isEqual:@"fit"]) {
            for (NSView *t in _tiles) if ([t isKindOfClass:LPCompareTile.class]) [(LPCompareTile *)t fitImage];
        } else {
            CGFloat mag = firstImg.magnification;
            if ([command isEqual:@"zoomIn"]) mag *= 1.4;
            else if ([command isEqual:@"zoomOut"]) mag /= 1.4;
            else if ([command isEqual:@"100"]) mag = 1.0 / (self.window.backingScaleFactor ?: 2.0);
            else if (command.integerValue > 0) mag = (command.doubleValue / 100.0) / (self.window.backingScaleFactor ?: 2.0);
            NSPoint nc = [firstImg currentNormCenter];
            for (NSView *t in _tiles) if ([t isKindOfClass:LPCompareTile.class]) [(LPCompareTile *)t applySyncMag:mag normCenter:nc];
        }
    }
    NSString *vCmd = command.integerValue > 0 ? @"percent" : command;
    for (LPVideoHostView *vh in _videoTiles) [vh adjustZoom:vCmd amount:command.integerValue];
}

- (void)hitPlayAll:(id)s {
    if (!_videoTiles.count) return;
    BOOL anyPlaying = NO;
    for (LPVideoHostView *vh in _videoTiles) if ([vh isPlayingState]) { anyPlaying = YES; break; }
    for (LPVideoHostView *vh in _videoTiles) [vh setPlaybackPlaying:!anyPlaying];
    _playAllBtn.title = anyPlaying ? @"Play All" : @"Pause All";
}

- (void)hitSync:(id)s {
    if (_videoTiles.count < 2) return;
    double t = [_videoTiles[0] currentPlaybackTime];
    BOOL playing = [_videoTiles[0] isPlayingState];
    for (NSUInteger i = 1; i < _videoTiles.count; i++) {
        [_videoTiles[i] seekToPlaybackTime:t];
        [_videoTiles[i] setPlaybackPlaying:playing];
    }
    LPToastC("Synced video playback");
}

- (void)hitFit:(id)s { [self adjustZoom:@"fit"]; }
- (void)hitActual:(id)s { [self adjustZoom:@"100"]; }
- (void)hitExit:(id)s { [_owner.pane endCompare]; }

- (BOOL)handleKeyEvent:(NSEvent *)event {
    if (!_active || !_videoTiles.count) return NO;
    NSEventModifierFlags flags = event.modifierFlags & (NSEventModifierFlagShift |
        NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption);
    if (flags) return NO;
    unsigned short kc = event.keyCode;
    if (kc == 49 || kc == 40) { [self hitPlayAll:nil]; return YES; } // Space / K
    if (kc == 1) { [self hitSync:nil]; return YES; }                 // S: sync timestamps
    if (kc == 46) {                                                  // M: toggle mute all
        BOOL anyUnmuted = NO;
        for (LPVideoHostView *vh in _videoTiles) if (![vh isMutedState]) { anyUnmuted = YES; break; }
        for (LPVideoHostView *vh in _videoTiles) [vh setMutedState:anyUnmuted];
        return YES;
    }
    if (kc == 123 || kc == 124) {                                    // Left / Right: seek all +-5s
        double delta = (kc == 124) ? 5.0 : -5.0;
        for (LPVideoHostView *vh in _videoTiles) {
            [vh seekToPlaybackTime:MAX(0.0, [vh currentPlaybackTime] + delta)];
        }
        return YES;
    }
    return NO;
}

- (void)layout {
    [super layout];
    NSRect b = self.bounds;
    NSUInteger n = _tiles.count;
    CGFloat w = floor(b.size.width * _splitX);
    CGFloat h = floor(b.size.height * _splitY);
    if (n == 2) {
        _tiles[0].frame = NSMakeRect(0, 0, w, b.size.height);
        _tiles[1].frame = NSMakeRect(w, 0, b.size.width - w, b.size.height);
        _vLine.frame = NSMakeRect(w, 0, 1, b.size.height);
        _vLine.hidden = NO;
        _hLine.hidden = YES;
    } else if (n >= 3) {
        _tiles[0].frame = NSMakeRect(0, h, w, b.size.height - h);
        _tiles[1].frame = NSMakeRect(w, h, b.size.width - w, b.size.height - h);
        _tiles[2].frame = NSMakeRect(0, 0, n == 3 ? b.size.width : w, h);
        if (n >= 4) _tiles[3].frame = NSMakeRect(w, 0, b.size.width - w, h);
        _vLine.frame = NSMakeRect(w, n == 3 ? h : 0, 1, n == 3 ? (b.size.height - h) : b.size.height);
        _hLine.frame = NSMakeRect(0, h, b.size.width, 1);
        _vLine.hidden = NO;
        _hLine.hidden = NO;
    }
    for (NSUInteger i = 0; i < _tiles.count; i++) {
        NSView *v = _tiles[i];
        NSRect tf = v.frame;
        if ([v isKindOfClass:LPCompareTile.class]) {
            LPCompareTile *t = (LPCompareTile *)v;
            if (t.imgView.image && t.magnification <= t.minMagnification + 0.001) [t fitImage];
        }
        if (i < _badges.count) {
            NSTextField *badge = _badges[i];
            NSSize bs = badge.fittingSize;
            CGFloat bw = MIN(bs.width + 8, MAX(40, tf.size.width - 112));
            badge.frame = NSMakeRect(tf.origin.x + 10, NSMaxY(tf) - bs.height - 12, bw, bs.height + 4);
        }
        if (i < _controls.count) {
            _controls[i].frame = NSMakeRect(NSMaxX(tf) - 94, NSMaxY(tf) - 36, 84, 26);
        }
    }
    BOOL hasVideos = (_videoTiles.count > 0);
    _playAllBtn.hidden = !hasVideos;
    _syncBtn.hidden = (_videoTiles.count < 2);
    CGFloat x = 10;
    if (!_playAllBtn.hidden) { _playAllBtn.frame = NSMakeRect(x, 4, 68, 24); x += 72; }
    if (!_syncBtn.hidden)    { _syncBtn.frame = NSMakeRect(x, 4, 42, 24); x += 46; }
    _fitBtn.frame = NSMakeRect(x, 4, 34, 24); x += 38;
    _actualBtn.frame = NSMakeRect(x, 4, 46, 24); x += 50;
    _exitBtn.frame = NSMakeRect(x, 4, 84, 24); x += 92;
    _bar.frame = NSMakeRect(floor(NSMidX(b) - x / 2), 10, x, 32);
}
@end

#pragma mark - Multi-Core Convert / Resize / Export Sheet

LP_DIRECT_MEMBERS
@interface LPConvertController : NSObject
@property (nonatomic, weak) LPHost *host;
@property (nonatomic) NSArray<NSString *> *paths;
@property (nonatomic) NSWindow *sheet;
@property (nonatomic) NSPopUpButton *formatPop;
@property (nonatomic) NSSlider *qualitySlider;
@property (nonatomic) NSTextField *qualityLabel;
@property (nonatomic) NSPopUpButton *resizePop;
@property (nonatomic) NSButton *stripCheck;
@property (nonatomic) NSButton *removeBgCheck;
@property (nonatomic) NSPopUpButton *destPop;
@property (nonatomic) NSURL *chosenFolder;
@property (nonatomic) BOOL hasVideoOnly;
- (void)convertSingleVideo:(NSString *)path fmtIdx:(NSInteger)fmtIdx outFolder:(NSURL *)outFolder target:(LPHost *)target;
@end

typedef struct { const char *label, *uti, *ext; BOOL lossy, alpha; } LPImgFmt;
static const LPImgFmt kConvFmts[] = {
    {"JPEG (.jpg)",      "public.jpeg",         "jpg",  YES, NO},
    {"PNG (.png)",       "public.png",          "png",  NO,  YES},
    {"HEIC (.heic)",     "public.heic",         "heic", YES, YES},
    {"AVIF (.avif)",     "public.avif",         "avif", YES, YES},
    {"JPEG XL (.jxl)",   "public.jpeg-xl",      "jxl",  YES, YES},
    {"WebP (.webp)",     "org.webmproject.webp","webp", YES, YES},
    {"JPEG 2000 (.jp2)", "public.jpeg-2000",    "jp2",  YES, YES},
    {"GIF (.gif)",       "com.compuserve.gif",  "gif",  NO,  YES},
    {"TIFF (.tiff)",     "public.tiff",         "tiff", NO,  YES},
    {"BMP (.bmp)",       "com.microsoft.bmp",   "bmp",  NO,  NO},
    {"PDF (.pdf)",       "com.adobe.pdf",       "pdf",  NO,  NO},
};
enum { kConvFmtCount = (int)(sizeof(kConvFmts) / sizeof(kConvFmts[0])) };

static NSString *MissingEncoderHint(NSString *uti) {
    if ([uti isEqualToString:@"public.jpeg-xl"] && !FindCLITool("cjxl"))
        return LPS("Install JPEG XL encoder: brew install jpeg-xl");
    if ([uti isEqualToString:@"org.webmproject.webp"] && !FindCLITool("cwebp"))
        return LPS("Install WebP encoder: brew install webp");
    return nil;
}

@implementation LPConvertController
- (void)formatChanged:(id)sender {
    NSInteger idx = _formatPop.indexOfSelectedItem;
    if (_hasVideoOnly) {
        _qualitySlider.enabled = NO;
        _stripCheck.enabled = NO;
        _removeBgCheck.enabled = NO;
        return;
    }
    const LPImgFmt *f = &kConvFmts[MIN(kConvFmtCount - 1, MAX(0, (int)idx))];
    _qualitySlider.enabled = f->lossy;
    _qualityLabel.textColor = f->lossy ? NSColor.labelColor : NSColor.tertiaryLabelColor;
    _removeBgCheck.enabled = f->alpha;
    if (!f->alpha) _removeBgCheck.state = NSControlStateValueOff;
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

    const LPImgFmt *cf = &kConvFmts[MIN(kConvFmtCount - 1, MAX(0, (int)fmtIdx))];
    NSString *uti = LPS(cf->uti);
    NSString *ext = LPS(cf->ext);
    NSString *hint = MissingEncoderHint(uti);
    if (hint) { LPToastOnHost(target, hint); return; }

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

    LPToastOnHost(target, items.count == 1 ? LPS("Converting…")
                  : [NSString stringWithFormat:@"Converting %lu items…", (unsigned long)items.count]);

    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    LPSetDockProgress(0.05);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        __block atomic_int okCount = 0;
        __block atomic_int doneCount = 0;
        __block NSURL *singleOutURL = nil;
        NSUInteger totalCount = MAX((NSUInteger)1, items.count);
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
                            if (WriteCGImageToURL(work, dst, uti, quality, props, strip)) {
                                atomic_fetch_add(&okCount, 1);
                                if (items.count == 1) singleOutURL = dst;
                            }
                            CGImageRelease(work);
                        }
                    }
                    int done = atomic_fetch_add(&doneCount, 1) + 1;
                    LPSetDockProgress((double)done / (double)totalCount);
                }
                dispatch_semaphore_signal(sem);
            });
        }
        dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);
        LPSetDockProgress(-1.0);
        double elapsed = CFAbsoluteTimeGetCurrent() - t0;
        int n = atomic_load(&okCount);
        if (n == 1 && singleOutURL) {
            NSString *sum = [NSString stringWithFormat:@"%@ · %@ (%.1fs)",
                             singleOutURL.lastPathComponent, FormatByteSize(FileSizeOnDisk(singleOutURL.path)), elapsed];
            LPShowExportResultChip(target, singleOutURL, sum);
            dispatch_async(dispatch_get_main_queue(), ^{ [target dispatch:@"changed" value:@"" number:0]; });
        } else {
            LPToastAndChangeOnHostMain(target, n > 0
                ? [NSString stringWithFormat:@"Converted %d %@ in %.1fs", n, n == 1 ? @"image" : @"images", elapsed]
                : LPS("Couldn’t convert selected items"), n > 0);
        }
    });
}

- (void)convertSingleVideo:(NSString *)path fmtIdx:(NSInteger)fmtIdx outFolder:(NSURL *)outFolder target:(LPHost *)target {
    if (LPIsPhotoURI(path) || LPIsMKVPath(path)) {
        LPToastCOnHost(target, "Video export supports MP4/MOV/M4V files on disk");
        return;
    }
    NSURL *src = [NSURL fileURLWithPath:path];
    NSURL *dir = outFolder ?: src.URLByDeletingLastPathComponent;
    NSString *stem = path.lastPathComponent.stringByDeletingPathExtension;
    if (fmtIdx == 2) {
        // Animated GIF export (up to 10s at 12fps, max 480px)
        LPToastCOnHost(target, "Exporting animated GIF…");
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
                    LPSetDockProgress((double)(i + 1) / (double)MAX(1, frames));
                }
                BOOL ok = CGImageDestinationFinalize(dest);
                CFRelease(dest);
                LPSetDockProgress(-1.0);
                if (ok) {
                    LPShowExportResultChip(target, dst, [@"Exported " stringByAppendingString:dst.lastPathComponent]);
                    dispatch_async(dispatch_get_main_queue(), ^{ [target dispatch:@"changed" value:@"" number:0]; });
                } else {
                    LPToastAndChangeOnHostMain(target, LPS("Couldn’t export GIF"), NO);
                }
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
    if (!exp) { LPToastCOnHost(target, "Couldn’t export video"); return; }
    exp.outputURL = dst;
    exp.outputFileType = ftype;
    LPToastCOnHost(target, "Exporting video…");
    LPSetDockProgress(0.25);
    [exp exportAsynchronouslyWithCompletionHandler:^{
        LPSetDockProgress(-1.0);
        BOOL ok = (exp.status == AVAssetExportSessionStatusCompleted);
        if (ok) {
            LPShowExportResultChip(target, dst, [@"Exported " stringByAppendingString:dst.lastPathComponent]);
            dispatch_async(dispatch_get_main_queue(), ^{ [target dispatch:@"changed" value:@"" number:0]; });
        } else {
            LPToastAndChangeOnHostMain(target, LPS("Couldn’t export video"), NO);
        }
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
    else { for (int i = 0; i < kConvFmtCount; i++) [fmt addItemWithTitle:LPS(kConvFmts[i].label)]; }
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

LP_DIRECT_MEMBERS
@interface LPBatchRenameController : NSObject
@property (nonatomic, weak) LPHost *host;
@property (nonatomic) NSArray<NSString *> *paths;
@property (nonatomic) NSWindow *sheet;
@property (nonatomic) NSSegmentedControl *modeSeg;
@property (nonatomic) NSTextField *fieldA, *fieldB, *labelA, *labelB;
@property (nonatomic) NSTextField *previewLabel;
@property (nonatomic) NSButton *applyBtn;
- (NSArray<NSString *> *)computeNewNames;
- (void)updatePreview;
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
        LPToastOnHost(target, [NSString stringWithFormat:@"Renamed %lu files", (unsigned long)(pairs.count / 2)]);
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
    fa.delegate = (id)ctrl; ctrl.fieldA = fa; [cv addSubview:fa];

    NSTextField *lb = [NSTextField labelWithString:@"Start At:"];
    lb.alignment = NSTextAlignmentRight; lb.frame = NSMakeRect(20, 184, 92, 18);
    ctrl.labelB = lb; [cv addSubview:lb];
    NSTextField *fb = [[NSTextField alloc] initWithFrame:NSMakeRect(120, 181, 320, 24)];
    fb.delegate = (id)ctrl; ctrl.fieldB = fb; [cv addSubview:fb];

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

#pragma mark - Compress to Target Size (Images & Video, On-Device)

static NSString *FormatByteSize(uint64_t bytes) {
    if (bytes >= 1024ULL * 1024ULL * 1024ULL)
        return [NSString stringWithFormat:@"%.2f GB", (double)bytes / (1024.0 * 1024.0 * 1024.0)];
    if (bytes >= 1024ULL * 1024ULL)
        return [NSString stringWithFormat:@"%.1f MB", (double)bytes / (1024.0 * 1024.0)];
    if (bytes >= 1024ULL)
        return [NSString stringWithFormat:@"%.0f KB", (double)bytes / 1024.0];
    return [NSString stringWithFormat:@"%llu B", bytes];
}

static NSString *TargetSizeTag(uint64_t bytes) {
    if (bytes >= 1024ULL * 1024ULL && (bytes % (1024ULL * 1024ULL)) == 0)
        return [NSString stringWithFormat:@"%lluMB", bytes / (1024ULL * 1024ULL)];
    if (bytes >= 1024ULL * 1024ULL)
        return [NSString stringWithFormat:@"%.1fMB", (double)bytes / (1024.0 * 1024.0)];
    return [NSString stringWithFormat:@"%lluKB", MAX(1ULL, bytes / 1024ULL)];
}

static uint64_t FileSizeOnDisk(NSString *path) {
    if (!path.length || LPIsPhotoURI(path)) return 0;
    NSDictionary *attrs = [NSFileManager.defaultManager attributesOfItemAtPath:path error:nil];
    return [attrs[NSFileSize] unsignedLongLongValue];
}

static NSData *EncodeCGImageData(CGImageRef cg, NSString *uti, double quality, NSDictionary *metadata, BOOL stripMeta) {
    if (!cg || !uti.length) return nil;
    NSMutableData *buf = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)buf,
                                                                  (__bridge CFStringRef)uti, 1, NULL);
    if (!dest) return nil;
    NSMutableDictionary *opts = [NSMutableDictionary dictionary];
    opts[(__bridge id)kCGImageDestinationLossyCompressionQuality] = @(MAX(0.08, MIN(1.0, quality)));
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
    return ok ? buf : nil;
}

BOOL LPCompressImageToTarget(NSString *srcPath, NSURL *dstURL, NSString *uti, uint64_t targetBytes, BOOL stripMeta, uint64_t *outFinalBytes) {
    if (!srcPath.length || !dstURL || targetBytes < 4096) return NO;
    if (!uti.length) uti = @"public.jpeg";
    BOOL isJxl = [uti isEqualToString:@"public.jpeg-xl"];
    BOOL isWebp = [uti isEqualToString:@"org.webmproject.webp"];
    BOOL isLossless = [uti isEqualToString:@"public.png"] || [uti isEqualToString:@"com.compuserve.gif"] || [uti isEqualToString:@"public.tiff"];
    NSDictionary *props = nil;
    CGImageRef orig = LoadUprightCGImage(srcPath, 2.0, &props, nil);
    if (!orig) return NO;

    NSData *bestData = nil;
    CGImageRef current = CGImageRetain(orig);

    for (int scaleRound = 0; scaleRound < 5; scaleRound++) {
        NSString *roundPng = nil;
        if (isJxl || isWebp) {
            roundPng = [NSTemporaryDirectory() stringByAppendingPathComponent:
                [NSString stringWithFormat:@"redroom-cmp-%@.png", NSUUID.UUID.UUIDString]];
            if (!WriteCGImageToURL(current, [NSURL fileURLWithPath:roundPng], @"public.png", 1.0, props, stripMeta)) {
                roundPng = nil;
                break;
            }
        }
        NSData *(^encodeQ)(double) = ^NSData *(double q) {
            if (roundPng) return EncodeExternalFromPNG(roundPng, uti, q, 0, stripMeta);
            return EncodeCGImageData(current, uti, q, props, stripMeta);
        };

        NSData *roundProbe = nil;
        if (isWebp && roundPng) {
            // cwebp supports direct multi-pass byte-target sizing in one shot.
            NSData *d = EncodeExternalFromPNG(roundPng, uti, 0.85, targetBytes, stripMeta);
            if (d.length > 0 && d.length <= targetBytes) { bestData = d; [NSFileManager.defaultManager removeItemAtPath:roundPng error:nil]; break; }
            roundProbe = d;
        } else if (isLossless) {
            NSData *d = encodeQ(1.0);
            if (d.length > 0 && d.length <= targetBytes) { bestData = d; break; }
            roundProbe = d;
        } else {
            NSData *hi = encodeQ(0.94);
            if (hi.length > 0 && hi.length <= targetBytes) {
                NSData *top = encodeQ(0.98);
                bestData = (top.length > 0 && top.length <= targetBytes) ? top : hi;
                if (roundPng) [NSFileManager.defaultManager removeItemAtPath:roundPng error:nil];
                break;
            }

            double loQ = (scaleRound == 0) ? 0.45 : (scaleRound < 4 ? 0.35 : 0.12);
            NSData *loData = encodeQ(loQ);
            if (loData.length > 0 && loData.length <= targetBytes) {
                double lo = loQ, hiQ = 0.94;
                double loSz = (double)loData.length, hiSz = (double)(hi.length ?: targetBytes * 2);
                bestData = loData;
                uint64_t sweetSpot = (uint64_t)((double)targetBytes * 0.95);
                for (int it = 0; it < 6 && bestData.length < sweetSpot; it++) {
                    double mid = 0.5 * (lo + hiQ);
                    if (it < 2 && hiSz > loSz + 512.0) {
                        double frac = ((double)targetBytes - loSz) / (hiSz - loSz);
                        double est = lo + (hiQ - lo) * MAX(0.15, MIN(0.85, frac));
                        mid = 0.5 * (mid + est);
                    }
                    NSData *d = encodeQ(mid);
                    if (d.length > 0 && d.length <= targetBytes) {
                        bestData = d;
                        lo = mid;
                        loSz = (double)d.length;
                    } else {
                        hiQ = mid;
                        if (d.length > 0) hiSz = (double)d.length;
                    }
                }
                if (roundPng) [NSFileManager.defaultManager removeItemAtPath:roundPng error:nil];
                break;
            }
            roundProbe = loData ?: hi;
        }
        if (roundPng) [NSFileManager.defaultManager removeItemAtPath:roundPng error:nil];

        // Even minimum quality at this resolution exceeds target: downscale proportionally.
        bestData = roundProbe;
        size_t cw = CGImageGetWidth(current), ch = CGImageGetHeight(current);
        if (MAX(cw, ch) <= 160 || scaleRound == 4) break;
        double ratio = (roundProbe.length > 0) ? sqrt((double)targetBytes / (double)roundProbe.length) * 0.90 : 0.70;
        double factor = MAX(0.25, MIN(0.82, ratio));
        CGImageRef smaller = ResizeCGImage(current, 0, factor);
        CGImageRelease(current);
        current = smaller;
        if (!current) break;
    }

    if (current) CGImageRelease(current);
    CGImageRelease(orig);
    if (!bestData.length) return NO;
    BOOL ok = [bestData writeToURL:dstURL atomically:YES];
    if (ok && outFinalBytes) *outFinalBytes = bestData.length;
    return ok;
}

static AVAsset *ResolveAssetForCompress(NSString *path, NSURL **outTempRemux) {
    if (LPIsPhotoURI(path)) {
        __block AVAsset *loaded = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        LPPhotoRequestPlayerItem(path, ^(AVPlayerItem *item) {
            loaded = item.asset;
            dispatch_semaphore_signal(sem);
        });
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC));
        return loaded;
    }
    if (LPIsDemuxedPath(path)) {
        NSURL *tmp = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
                      [NSString stringWithFormat:@"redroom-cmp-%@.mp4", NSUUID.UUID.UUIDString]]];
        if (LPRemuxFileToMP4Sync(path, tmp)) {
            if (outTempRemux) *outTempRemux = tmp;
            return [AVURLAsset URLAssetWithURL:tmp options:nil];
        }
        return nil;
    }
    return [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
}

static BOOL TranscodeAssetToMP4(AVAsset *asset, NSURL *dstURL, LPVideoCompressPlan plan, BOOL hevc,
                                BOOL muteAudio, void (^progress)(double)) {
    AVAssetTrack *vTrack = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
    if (!vTrack) return NO;
    AVAssetTrack *aTrack = (!muteAudio && plan.audio_bps > 0) ? [asset tracksWithMediaType:AVMediaTypeAudio].firstObject : nil;
    double durSec = CMTimeGetSeconds(asset.duration);
    if (!isfinite(durSec) || durSec <= 0) durSec = 1.0;

    NSError *err = nil;
    AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:&err];
    if (!reader) return NO;

    NSDictionary *vReadOpts = @{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) };
    AVAssetReaderTrackOutput *vOut = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:vTrack outputSettings:vReadOpts];
    vOut.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:vOut]) return NO;
    [reader addOutput:vOut];

    AVAssetReaderTrackOutput *aOut = nil;
    if (aTrack) {
        NSDictionary *aReadOpts = @{
            AVFormatIDKey: @(kAudioFormatLinearPCM),
            AVLinearPCMBitDepthKey: @16,
            AVLinearPCMIsBigEndianKey: @NO,
            AVLinearPCMIsFloatKey: @NO,
            AVLinearPCMIsNonInterleaved: @NO,
        };
        aOut = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:aTrack outputSettings:aReadOpts];
        aOut.alwaysCopiesSampleData = NO;
        if ([reader canAddOutput:aOut]) [reader addOutput:aOut];
        else aOut = nil;
    }

    [NSFileManager.defaultManager removeItemAtURL:dstURL error:nil];
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:dstURL fileType:AVFileTypeMPEG4 error:&err];
    if (!writer) return NO;
    writer.shouldOptimizeForNetworkUse = YES;

    NSMutableDictionary *comp = [@{
        AVVideoAverageBitRateKey: @(plan.video_bps),
        AVVideoMaxKeyFrameIntervalDurationKey: @2.0,
    } mutableCopy];
    if (!hevc) comp[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel;
    NSDictionary *vWriteOpts = @{
        AVVideoCodecKey: hevc ? AVVideoCodecTypeHEVC : AVVideoCodecTypeH264,
        AVVideoWidthKey: @(plan.out_width),
        AVVideoHeightKey: @(plan.out_height),
        AVVideoScalingModeKey: AVVideoScalingModeResizeAspectFill,
        AVVideoCompressionPropertiesKey: comp,
    };
    AVAssetWriterInput *vIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:vWriteOpts];
    vIn.expectsMediaDataInRealTime = NO;
    vIn.transform = vTrack.preferredTransform;
    if (![writer canAddInput:vIn]) return NO;
    [writer addInput:vIn];

    AVAssetWriterInput *aIn = nil;
    if (aOut) {
        NSDictionary *aWriteOpts = @{
            AVFormatIDKey: @(kAudioFormatMPEG4AAC),
            AVEncoderBitRateKey: @(plan.audio_bps),
            AVSampleRateKey: @(plan.audio_sample_rate ?: 44100),
            AVNumberOfChannelsKey: @(plan.audio_channels ?: 2),
        };
        aIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:aWriteOpts];
        aIn.expectsMediaDataInRealTime = NO;
        if ([writer canAddInput:aIn]) [writer addInput:aIn];
        else aIn = nil;
    }

    if (![reader startReading] || ![writer startWriting]) return NO;
    [writer startSessionAtSourceTime:kCMTimeZero];

    dispatch_group_t grp = dispatch_group_create();
    double minStep = plan.max_fps > 0 ? (0.85 / (double)plan.max_fps) : 0.0;

    dispatch_group_enter(grp);
    dispatch_queue_t vq = dispatch_queue_create("app.redroom.compress.v", DISPATCH_QUEUE_SERIAL);
    __block double lastPts = -10.0;
    __block double lastProg = -1.0;
    [vIn requestMediaDataWhenReadyOnQueue:vq usingBlock:^{
        while (vIn.isReadyForMoreMediaData) {
            if (writer.status != AVAssetWriterStatusWriting) {
                [vIn markAsFinished];
                dispatch_group_leave(grp);
                return;
            }
            CMSampleBufferRef sb = [vOut copyNextSampleBuffer];
            if (!sb) {
                [vIn markAsFinished];
                dispatch_group_leave(grp);
                return;
            }
            double pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb));
            if (minStep > 0 && isfinite(pts) && (pts - lastPts) < minStep) {
                CFRelease(sb);
                continue;
            }
            if (isfinite(pts)) lastPts = pts;
            [vIn appendSampleBuffer:sb];
            CFRelease(sb);
            if (progress && isfinite(pts) && durSec > 0) {
                double p = MAX(0.0, MIN(1.0, pts / durSec));
                if (p - lastProg >= 0.12) { lastProg = p; progress(p); }
            }
        }
    }];

    if (aIn && aOut) {
        dispatch_group_enter(grp);
        dispatch_queue_t aq = dispatch_queue_create("app.redroom.compress.a", DISPATCH_QUEUE_SERIAL);
        [aIn requestMediaDataWhenReadyOnQueue:aq usingBlock:^{
            while (aIn.isReadyForMoreMediaData) {
                if (writer.status != AVAssetWriterStatusWriting) {
                    [aIn markAsFinished];
                    dispatch_group_leave(grp);
                    return;
                }
                CMSampleBufferRef sb = [aOut copyNextSampleBuffer];
                if (!sb) {
                    [aIn markAsFinished];
                    dispatch_group_leave(grp);
                    return;
                }
                [aIn appendSampleBuffer:sb];
                CFRelease(sb);
            }
        }];
    }

    dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);
    if (reader.status == AVAssetReaderStatusFailed) {
        [writer cancelWriting];
        [NSFileManager.defaultManager removeItemAtURL:dstURL error:nil];
        return NO;
    }
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    BOOL ok = (writer.status == AVAssetWriterStatusCompleted);
    if (!ok) {
        if (writer.error) NSLog(@"Redroom compress failed: %@", writer.error);
        [NSFileManager.defaultManager removeItemAtURL:dstURL error:nil];
    }
    return ok;
}

BOOL LPCompressVideoToTarget(NSString *srcPath, NSURL *dstURL, uint64_t targetBytes, BOOL hevc, BOOL muteAudio,
                             void (^progress)(double), uint64_t *outFinalBytes) {
    if (!srcPath.length || !dstURL || targetBytes < 32768) return NO;
    NSURL *tempRemux = nil;
    AVAsset *asset = ResolveAssetForCompress(srcPath, &tempRemux);
    BOOL ok = NO;
    uint64_t finalSz = 0;

    if (asset) {
        AVAssetTrack *vTrack = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        if (vTrack) {
            double dur = CMTimeGetSeconds(asset.duration);
            if (!isfinite(dur) || dur <= 0) dur = 1.0;
            uint32_t rawW = (uint32_t)MAX(64, llround(fabs(vTrack.naturalSize.width)));
            uint32_t rawH = (uint32_t)MAX(64, llround(fabs(vTrack.naturalSize.height)));
            BOOL hasAudio = !muteAudio && ([asset tracksWithMediaType:AVMediaTypeAudio].count > 0);
            LPVideoCompressPlan plan;
            uint32_t cflags = (hasAudio ? 1U : 0U) | (hevc ? 2U : 0U);
            redroom_plan_video_compress(targetBytes, dur, rawW, rawH, cflags, &plan);
            for (int attempt = 0; attempt < 3; attempt++) {
                ok = TranscodeAssetToMP4(asset, dstURL, plan, hevc, muteAudio, attempt == 0 ? progress : nil);
                if (!ok) break;
                finalSz = FileSizeOnDisk(dstURL.path);
                if (finalSz > 0 && finalSz <= targetBytes) break;
                if (attempt < 2) redroom_adjust_video_plan(&plan, targetBytes, finalSz);
            }
        }
    } else if (LPIsDemuxedPath(srcPath)) {
        // Fallback for non-MP4 codecs (e.g. VP9 WebM, AV1 MKV, MJPEG AVI): hardware decode -> VideoToolbox encode.
        NSUInteger pw = 0, ph = 0; double dur = 0;
        LPMKVProbeDimensions(srcPath, &pw, &ph, &dur, NULL);
        if (dur <= 0) dur = 1.0;
        LPVideoCompressPlan plan;
        redroom_plan_video_compress(targetBytes, dur, (uint32_t)(pw ?: 1280), (uint32_t)(ph ?: 720), hevc ? 2U : 0U, &plan);
        for (int attempt = 0; attempt < 3; attempt++) {
            ok = LPTranscodeDemuxedVideoToMP4(srcPath, dstURL, plan, hevc);
            if (!ok) break;
            finalSz = FileSizeOnDisk(dstURL.path);
            if (finalSz > 0 && finalSz <= targetBytes) break;
            if (attempt < 2) redroom_adjust_video_plan(&plan, targetBytes, finalSz);
        }
    }

    if (tempRemux) [NSFileManager.defaultManager removeItemAtURL:tempRemux error:nil];
    if (ok && outFinalBytes) *outFinalBytes = finalSz;
    return ok;
}

LP_DIRECT_MEMBERS
@interface LPCompressController : NSObject
@property (nonatomic, weak) LPHost *host;
@property (nonatomic) NSArray<NSString *> *paths;
@property (nonatomic) NSWindow *sheet;
@property (nonatomic) NSSegmentedControl *presetSeg;
@property (nonatomic) NSTextField *sizeField;
@property (nonatomic) NSPopUpButton *unitPop;
@property (nonatomic) NSPopUpButton *formatPop;
@property (nonatomic) NSButton *optCheck;
@property (nonatomic) NSPopUpButton *destPop;
@property (nonatomic) NSTextField *planLabel;
@property (nonatomic) NSURL *chosenFolder;
@property (nonatomic) BOOL anyVideo;
@property (nonatomic) BOOL anyImage;
// Probed metadata for single-file live plan preview
@property (nonatomic) uint64_t singleSrcBytes;
@property (nonatomic) double singleDur;
@property (nonatomic) uint32_t singleW, singleH;
@property (nonatomic) BOOL singleRotated;
@property (nonatomic) BOOL singleHasAudio;
- (uint64_t)currentTargetBytes;
- (void)updatePlanPreview;
@end

@implementation LPCompressController

- (uint64_t)currentTargetBytes {
    double val = _sizeField.doubleValue;
    if (!isfinite(val) || val <= 0) return 0;
    BOOL isMB = (_unitPop.indexOfSelectedItem == 0);
    return (uint64_t)llround(val * (isMB ? (1024.0 * 1024.0) : 1024.0));
}

- (void)updatePlanPreview {
    uint64_t target = [self currentTargetBytes];
    if (target < 4096) {
        _planLabel.stringValue = @"Enter a target size (at least 5 KB for images, 50 KB for video).";
        return;
    }
    if (_paths.count == 1 && _anyVideo) {
        BOOL hevc = (_formatPop.indexOfSelectedItem == 1);
        BOOL mute = (_optCheck.state == NSControlStateValueOn);
        LPVideoCompressPlan p;
        uint32_t cflags = ((_singleHasAudio && !mute) ? 1U : 0U) | (hevc ? 2U : 0U);
        redroom_plan_video_compress(target, _singleDur > 0 ? _singleDur : 10.0,
                                    _singleW ?: 1920, _singleH ?: 1080,
                                    cflags, &p);
        uint32_t dw = _singleRotated ? p.out_height : p.out_width;
        uint32_t dh = _singleRotated ? p.out_width : p.out_height;
        NSString *codec = hevc ? @"HEVC" : @"H.264";
        NSString *vRate = p.video_bps >= 1000000
            ? [NSString stringWithFormat:@"%.1f Mbps", (double)p.video_bps / 1e6]
            : [NSString stringWithFormat:@"%llu kbps", p.video_bps / 1000];
        NSString *aPart = p.audio_bps > 0 ? [NSString stringWithFormat:@" + %u kbps AAC", p.audio_bps / 1000] : @" (muted)";
        NSString *fpsPart = p.max_fps > 0 ? [NSString stringWithFormat:@" · %u fps", p.max_fps] : @"";
        NSString *pctPart = @"";
        if (_singleSrcBytes > target) {
            int pct = (int)llround((1.0 - (double)target / (double)_singleSrcBytes) * 100.0);
            pctPart = [NSString stringWithFormat:@" · ~%d%% smaller", pct];
        } else if (_singleSrcBytes > 0) {
            pctPart = [NSString stringWithFormat:@" · already under %@", TargetSizeTag(target)];
        }
        _planLabel.stringValue = [NSString stringWithFormat:@"%u × %u%@ · %@ %@%@%@",
                                  dw, dh, fpsPart, codec, vRate, aPart, pctPart];
    } else if (_paths.count == 1 && _anyImage) {
        NSString *pctPart = @"";
        if (_singleSrcBytes > target) {
            int pct = (int)llround((1.0 - (double)target / (double)_singleSrcBytes) * 100.0);
            pctPart = [NSString stringWithFormat:@" (~%d%% smaller)", pct];
        } else if (_singleSrcBytes > 0) {
            pctPart = [NSString stringWithFormat:@" (already %@)", FormatByteSize(_singleSrcBytes)];
        }
        _planLabel.stringValue = [NSString stringWithFormat:@"Auto quality & resolution search to stay under %@%@",
                                  FormatByteSize(target), pctPart];
    } else {
        _planLabel.stringValue = [NSString stringWithFormat:@"Each of %lu files will be compressed under %@ on-device",
                                  (unsigned long)_paths.count, FormatByteSize(target)];
    }
}

- (void)presetChanged:(id)sender {
    NSInteger idx = _presetSeg.selectedSegment;
    if (_anyVideo) {
        // 8 MB (Discord), 10 MB (Slack), 25 MB (Email), 100 MB, Custom
        static const double mbVals[4] = {8, 10, 25, 100};
        if (idx >= 0 && idx < 4) {
            _sizeField.stringValue = [NSString stringWithFormat:@"%.0f", mbVals[idx]];
            [_unitPop selectItemAtIndex:0]; // MB
        } else {
            [_sheet makeFirstResponder:_sizeField];
        }
    } else {
        // 200 KB, 500 KB, 1 MB, 5 MB, Custom
        if (idx == 0) { _sizeField.stringValue = @"200"; [_unitPop selectItemAtIndex:1]; }
        else if (idx == 1) { _sizeField.stringValue = @"500"; [_unitPop selectItemAtIndex:1]; }
        else if (idx == 2) { _sizeField.stringValue = @"1";   [_unitPop selectItemAtIndex:0]; }
        else if (idx == 3) { _sizeField.stringValue = @"5";   [_unitPop selectItemAtIndex:0]; }
        else { [_sheet makeFirstResponder:_sizeField]; }
    }
    [self updatePlanPreview];
}

- (void)controlTextDidChange:(NSNotification *)note {
    _presetSeg.selectedSegment = 4; // Custom
    [self updatePlanPreview];
}

- (void)optionChanged:(id)sender { [self updatePlanPreview]; }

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

static const struct { const char *label, *uti, *ext; } kCmpImgFmts[] = {
    {"JPEG (.jpg — Most Compatible)",     "public.jpeg",         "jpg"},
    {"HEIC (.heic — Smaller)",            "public.heic",         "heic"},
    {"AVIF (.avif — Smallest)",           "public.avif",         "avif"},
    {"JPEG XL (.jxl — Next-Gen)",         "public.jpeg-xl",      "jxl"},
    {"WebP (.webp — Web)",                "org.webmproject.webp","webp"},
    {"PNG (.png — Auto-Resize)",          "public.png",          "png"},
    {"JPEG 2000 (.jp2)",                  "public.jpeg-2000",    "jp2"},
    {"GIF (.gif)",                        "com.compuserve.gif",  "gif"},
    {"TIFF (.tiff)",                      "public.tiff",         "tiff"},
};
enum { kCmpImgFmtCount = (int)(sizeof(kCmpImgFmts) / sizeof(kCmpImgFmts[0])) };

static const struct { const char *label, *uti, *ext; BOOL hevc; } kCmpMixFmts[] = {
    {"JPEG + MP4 H.264 (Compatible)", "public.jpeg",          "jpg",  NO},
    {"HEIC + MP4 HEVC (Smaller)",     "public.heic",          "heic", YES},
    {"AVIF + MP4 HEVC (Smallest)",    "public.avif",          "avif", YES},
    {"JPEG XL + MP4 HEVC",            "public.jpeg-xl",       "jxl",  YES},
    {"WebP + MP4 H.264",              "org.webmproject.webp", "webp", NO},
};
enum { kCmpMixFmtCount = (int)(sizeof(kCmpMixFmts) / sizeof(kCmpMixFmts[0])) };

- (void)runCompress:(id)sender {
    uint64_t targetBytes = [self currentTargetBytes];
    if (targetBytes < (_anyVideo ? 50000ULL : 4096ULL)) {
        NSBeep();
        return;
    }
    NSInteger fmtIdx = _formatPop.indexOfSelectedItem;
    BOOL optOn = (_optCheck.state == NSControlStateValueOn);
    BOOL useFolder = (_destPop.indexOfSelectedItem == 1 && _chosenFolder != nil);
    NSURL *outFolder = _chosenFolder;
    LPHost *target = _host;
    NSArray<NSString *> *items = _paths;
    BOOL anyVid = _anyVideo, anyImg = _anyImage;
    NSString *tag = TargetSizeTag(targetBytes);

    NSString *imgUTI = @"public.jpeg", *imgExt = @"jpg";
    BOOL hevc = NO;
    if (anyVid && !anyImg) {
        hevc = (fmtIdx == 1);
    } else if (!anyVid && anyImg) {
        int fi = MIN(kCmpImgFmtCount - 1, MAX(0, (int)fmtIdx));
        imgUTI = LPS(kCmpImgFmts[fi].uti);
        imgExt = LPS(kCmpImgFmts[fi].ext);
    } else {
        int fi = MIN(kCmpMixFmtCount - 1, MAX(0, (int)fmtIdx));
        imgUTI = LPS(kCmpMixFmts[fi].uti);
        imgExt = LPS(kCmpMixFmts[fi].ext);
        hevc = kCmpMixFmts[fi].hevc;
    }
    if (anyImg) {
        NSString *hint = MissingEncoderHint(imgUTI);
        if (hint) { LPToastOnHost(target, hint); return; }
    }

    [_host.window endSheet:_sheet returnCode:NSModalResponseOK];

    LPToastOnHost(target, items.count == 1
        ? [NSString stringWithFormat:@"Compressing under %@…", FormatByteSize(targetBytes)]
        : [NSString stringWithFormat:@"Compressing %lu items under %@…", (unsigned long)items.count, FormatByteSize(targetBytes)]);

    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    LPSetDockProgress(0.05);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        __block atomic_int okCount = 0;
        __block atomic_int doneCount = 0;
        __block uint64_t totalSrc = 0;
        __block uint64_t totalDst = 0;
        __block NSString *singleOutName = nil;
        __block NSURL *singleOutURL = nil;
        NSUInteger totalWork = MAX((NSUInteger)1, items.count);

        BOOL muteAudio = (anyVid && !anyImg) ? optOn : NO;
        BOOL stripMeta = (!anyVid || anyImg) ? optOn : NO;

        // Process images in parallel, videos sequentially (VideoToolbox hardware encoder saturates silicon cleanly).
        NSMutableArray<NSString *> *imgs = [NSMutableArray array];
        NSMutableArray<NSString *> *vids = [NSMutableArray array];
        for (NSString *p in items) {
            if (LPIsVideoPath(p)) [vids addObject:p];
            else if (!LPIsAudioPath(p) && !LPIsStreamURL(p)) [imgs addObject:p];
        }

        if (imgs.count) {
            NSLock *statLock = [NSLock new];
            NSUInteger workers = MAX((NSUInteger)2, MIN((NSUInteger)8, NSProcessInfo.processInfo.activeProcessorCount));
            dispatch_semaphore_t sem = dispatch_semaphore_create((long)workers);
            dispatch_group_t grp = dispatch_group_create();
            dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
            for (NSString *p in imgs) {
                dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
                dispatch_group_async(grp, q, ^{
                    @autoreleasepool {
                        NSString *origName = LPIsPhotoURI(p) ? LPPhotoTitle(p, YES) : p.lastPathComponent;
                        NSString *stem = origName.stringByDeletingPathExtension;
                        NSURL *dir = outFolder ?: (LPIsPhotoURI(p)
                            ? [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Desktop"]]
                            : [NSURL fileURLWithPath:p.stringByDeletingLastPathComponent]);
                        NSURL *dst = UniqueOutURL(dir, [NSString stringWithFormat:@"%@-%@.%@", stem, tag, imgExt]);
                        uint64_t finalBytes = 0;
                        if (LPCompressImageToTarget(p, dst, imgUTI, targetBytes, stripMeta, &finalBytes)) {
                            atomic_fetch_add(&okCount, 1);
                            [statLock lock];
                            totalSrc += FileSizeOnDisk(p);
                            totalDst += finalBytes;
                            if (items.count == 1) { singleOutName = dst.lastPathComponent; singleOutURL = dst; }
                            [statLock unlock];
                        }
                        int done = atomic_fetch_add(&doneCount, 1) + 1;
                        LPSetDockProgress((double)done / (double)totalWork);
                    }
                    dispatch_semaphore_signal(sem);
                });
            }
            dispatch_group_wait(grp, DISPATCH_TIME_FOREVER);
        }

        for (NSUInteger vi = 0; vi < vids.count; vi++) {
            @autoreleasepool {
                NSString *p = vids[vi];
                NSString *origName = LPIsPhotoURI(p) ? LPPhotoTitle(p, YES) : p.lastPathComponent;
                NSString *stem = origName.stringByDeletingPathExtension;
                NSURL *dir = outFolder ?: (LPIsPhotoURI(p)
                    ? [NSURL fileURLWithPath:[NSHomeDirectory() stringByAppendingPathComponent:@"Desktop"]]
                    : [NSURL fileURLWithPath:p.stringByDeletingLastPathComponent]);
                NSURL *dst = UniqueOutURL(dir, [NSString stringWithFormat:@"%@-%@.mp4", stem, tag]);
                uint64_t finalBytes = 0;
                double baseFrac = (double)(imgs.count + vi) / (double)totalWork;
                double spanFrac = 1.0 / (double)totalWork;
                void (^prog)(double) = ^(double frac) {
                    int pct = (int)llround(frac * 100.0);
                    LPSetDockProgress(baseFrac + frac * spanFrac);
                    LPToastOnHostMain(target, vids.count == 1
                        ? [NSString stringWithFormat:@"Compressing video… %d%%", pct]
                        : [NSString stringWithFormat:@"Compressing video %lu/%lu… %d%%",
                           (unsigned long)(vi + 1), (unsigned long)vids.count, pct]);
                };
                if (LPCompressVideoToTarget(p, dst, targetBytes, hevc, muteAudio, prog, &finalBytes)) {
                    atomic_fetch_add(&okCount, 1);
                    totalSrc += FileSizeOnDisk(p);
                    totalDst += finalBytes;
                    if (items.count == 1) { singleOutName = dst.lastPathComponent; singleOutURL = dst; }
                }
            }
        }

        LPSetDockProgress(-1.0);
        double elapsed = CFAbsoluteTimeGetCurrent() - t0;
        int n = atomic_load(&okCount);
        NSString *msg = nil;
        if (n > 0) {
            if (n == 1 && totalDst > 0) {
                NSString *delta = (totalSrc > totalDst)
                    ? [NSString stringWithFormat:@" (%d%% smaller)",
                       (int)llround((1.0 - (double)totalDst / (double)totalSrc) * 100.0)]
                    : @"";
                msg = [NSString stringWithFormat:@"%@ · %@%@ · %.1fs",
                       singleOutName ?: @"file", FormatByteSize(totalDst), delta, elapsed];
                if (singleOutURL) {
                    LPShowExportResultChip(target, singleOutURL, msg);
                    dispatch_async(dispatch_get_main_queue(), ^{ [target dispatch:@"changed" value:@"" number:0]; });
                    return;
                }
            } else {
                msg = [NSString stringWithFormat:@"Compressed %d items (%@ total) in %.1fs",
                       n, FormatByteSize(totalDst), elapsed];
            }
        } else {
            msg = LPS("Couldn’t compress selected items");
        }
        LPToastAndChangeOnHostMain(target, msg, n > 0);
    });
}
@end

static LPCompressController *activeCompressCtrl;

void LPPresentCompressSheet(LPHost *target, NSArray<NSString *> *paths) {
    NSMutableArray<NSString *> *eligible = [NSMutableArray array];
    BOOL anyVideo = NO, anyImage = NO, anyPhotos = NO;
    uint64_t totalBytes = 0;
    for (NSString *p in paths) {
        if (LPIsAudioPath(p) || LPIsStreamURL(p)) continue;
        [eligible addObject:p];
        if (LPIsVideoPath(p)) anyVideo = YES; else anyImage = YES;
        if (LPIsPhotoURI(p)) anyPhotos = YES;
        totalBytes += FileSizeOnDisk(p);
    }
    if (!eligible.count) return;

    LPCompressController *ctrl = [LPCompressController new];
    ctrl.host = target;
    ctrl.paths = eligible;
    ctrl.anyVideo = anyVideo;
    ctrl.anyImage = anyImage;
    activeCompressCtrl = ctrl;

    // Quick metadata probe for single-item live plan preview
    if (eligible.count == 1) {
        NSString *p = eligible[0];
        ctrl.singleSrcBytes = FileSizeOnDisk(p);
        if (anyVideo && !LPIsPhotoURI(p)) {
            if (LPIsDemuxedPath(p)) {
                NSUInteger w = 0, h = 0; double dur = 0;
                LPMKVProbeDimensions(p, &w, &h, &dur, NULL);
                ctrl.singleW = (uint32_t)w; ctrl.singleH = (uint32_t)h;
                ctrl.singleDur = dur; ctrl.singleHasAudio = YES;
            } else {
                AVURLAsset *a = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:p] options:nil];
                double dur = CMTimeGetSeconds(a.duration);
                ctrl.singleDur = isfinite(dur) && dur > 0 ? dur : 0;
                AVAssetTrack *vt = [a tracksWithMediaType:AVMediaTypeVideo].firstObject;
                if (vt) {
                    ctrl.singleW = (uint32_t)llround(fabs(vt.naturalSize.width));
                    ctrl.singleH = (uint32_t)llround(fabs(vt.naturalSize.height));
                    CGAffineTransform tr = vt.preferredTransform;
                    ctrl.singleRotated = (fabs(tr.b) > 0.5 && fabs(tr.c) > 0.5);
                }
                ctrl.singleHasAudio = ([a tracksWithMediaType:AVMediaTypeAudio].count > 0);
            }
        }
    }

    NSWindow *sheet = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 444, 304)
                                                  styleMask:NSWindowStyleMaskTitled
                                                    backing:NSBackingStoreBuffered defer:NO];
    ctrl.sheet = sheet;
    NSView *cv = sheet.contentView;

    NSTextField *hdr = [NSTextField labelWithString:@"Compress to Target Size"];
    hdr.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    hdr.frame = NSMakeRect(20, 266, 404, 22);
    [cv addSubview:hdr];

    NSString *subText;
    if (eligible.count == 1) {
        NSString *name = LPIsPhotoURI(eligible[0]) ? LPPhotoTitle(eligible[0], YES) : eligible[0].lastPathComponent;
        if (ctrl.singleSrcBytes > 0 && ctrl.singleDur > 0)
            subText = [NSString stringWithFormat:@"%@  ·  %@  ·  %@", name, FormatByteSize(ctrl.singleSrcBytes), LPFormatDuration(ctrl.singleDur)];
        else if (ctrl.singleSrcBytes > 0)
            subText = [NSString stringWithFormat:@"%@  ·  %@", name, FormatByteSize(ctrl.singleSrcBytes)];
        else
            subText = name;
    } else {
        subText = totalBytes > 0
            ? [NSString stringWithFormat:@"%lu selected items  ·  %@ total", (unsigned long)eligible.count, FormatByteSize(totalBytes)]
            : [NSString stringWithFormat:@"%lu selected items", (unsigned long)eligible.count];
    }
    NSTextField *sub = [NSTextField labelWithString:subText];
    sub.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    sub.textColor = NSColor.secondaryLabelColor;
    sub.lineBreakMode = NSLineBreakByTruncatingMiddle;
    sub.frame = NSMakeRect(20, 244, 404, 18);
    [cv addSubview:sub];

    NSArray<NSString *> *presetLabels = anyVideo
        ? @[@"8 MB", @"10 MB", @"25 MB", @"100 MB", @"Custom"]
        : @[@"200 KB", @"500 KB", @"1 MB", @"5 MB", @"Custom"];
    NSSegmentedControl *seg = [NSSegmentedControl segmentedControlWithLabels:presetLabels
                                                                trackingMode:NSSegmentSwitchTrackingSelectOne
                                                                      target:ctrl action:@selector(presetChanged:)];
    seg.selectedSegment = 1; // Default: 10 MB for video, 500 KB for images
    seg.frame = NSMakeRect(20, 206, 404, 26);
    ctrl.presetSeg = seg;
    [cv addSubview:seg];

    void (^addLabel)(NSString *, CGFloat) = ^(NSString *txt, CGFloat y) {
        NSTextField *l = [NSTextField labelWithString:txt];
        l.alignment = NSTextAlignmentRight;
        l.font = [NSFont systemFontOfSize:12.5];
        l.frame = NSMakeRect(20, y + 3, 86, 18);
        [cv addSubview:l];
    };

    addLabel(@"Target:", 168);
    NSTextField *sizeField = [[NSTextField alloc] initWithFrame:NSMakeRect(114, 166, 108, 24)];
    sizeField.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightMedium];
    sizeField.alignment = NSTextAlignmentRight;
    sizeField.delegate = (id)ctrl;
    ctrl.sizeField = sizeField;
    [cv addSubview:sizeField];

    NSPopUpButton *unitPop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(228, 165, 76, 26) pullsDown:NO];
    [unitPop addItemsWithTitles:@[@"MB", @"KB"]];
    unitPop.target = ctrl; unitPop.action = @selector(optionChanged:);
    ctrl.unitPop = unitPop;
    [cv addSubview:unitPop];

    addLabel(@"Format:", 130);
    NSPopUpButton *fmtPop = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(114, 128, 310, 26) pullsDown:NO];
    if (anyVideo && !anyImage) {
        [fmtPop addItemsWithTitles:@[@"MP4 (H.264 — Most Compatible)", @"MP4 (HEVC — Smaller / Sharper)"]];
    } else if (!anyVideo && anyImage) {
        for (int i = 0; i < kCmpImgFmtCount; i++) [fmtPop addItemWithTitle:LPS(kCmpImgFmts[i].label)];
    } else {
        for (int i = 0; i < kCmpMixFmtCount; i++) [fmtPop addItemWithTitle:LPS(kCmpMixFmts[i].label)];
    }
    fmtPop.target = ctrl; fmtPop.action = @selector(optionChanged:);
    ctrl.formatPop = fmtPop;
    [cv addSubview:fmtPop];

    NSString *optTitle = (anyVideo && !anyImage)
        ? @"Mute audio (more bitrate for video)"
        : @"Strip EXIF & GPS metadata";
    NSButton *opt = [NSButton checkboxWithTitle:optTitle target:ctrl action:@selector(optionChanged:)];
    opt.frame = NSMakeRect(114, 100, 310, 20);
    ctrl.optCheck = opt;
    [cv addSubview:opt];

    addLabel(@"Save to:", 66);
    NSPopUpButton *dest = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(114, 64, 310, 26) pullsDown:NO];
    [dest addItemsWithTitles:@[anyPhotos ? @"Desktop" : @"Same folder as original", @"Choose folder…"]];
    dest.target = ctrl; dest.action = @selector(destChanged:);
    ctrl.destPop = dest;
    [cv addSubview:dest];

    NSTextField *planLbl = [NSTextField labelWithString:@""];
    planLbl.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightRegular];
    planLbl.textColor = NSColor.secondaryLabelColor;
    planLbl.lineBreakMode = NSLineBreakByTruncatingTail;
    planLbl.frame = NSMakeRect(20, 42, 404, 16);
    ctrl.planLabel = planLbl;
    [cv addSubview:planLbl];

    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:ctrl action:@selector(cancel:)];
    cancel.frame = NSMakeRect(244, 10, 82, 28);
    cancel.keyEquivalent = @"\033";
    [cv addSubview:cancel];

    NSButton *go = [NSButton buttonWithTitle:@"Compress" target:ctrl action:@selector(runCompress:)];
    go.frame = NSMakeRect(334, 10, 90, 28);
    go.keyEquivalent = @"\r";
    go.bezelColor = NSColor.controlAccentColor;
    [cv addSubview:go];

    [ctrl presetChanged:nil];
    [target.window beginSheet:sheet completionHandler:^(NSModalResponse resp) { activeCompressCtrl = nil; }];
}

#pragma mark - Set as Default Photo & Video Viewer

typedef struct { const char *name, *idOrExt; BOOL isExt, isVideo, common; } LPDefFmt;
static const LPDefFmt kDefFmts[] = {
    {"JPEG", "public.jpeg",                    NO,  NO,  YES},
    {"PNG",  "public.png",                     NO,  NO,  YES},
    {"HEIC", "public.heic",                    NO,  NO,  YES},
    {"WebP", "org.webmproject.webp",           NO,  NO,  YES},
    {"GIF",  "com.compuserve.gif",             NO,  NO,  NO},
    {"TIFF", "public.tiff",                    NO,  NO,  NO},
    {"AVIF", "public.avif",                    NO,  NO,  NO},
    {"JXL",  "public.jpeg-xl",                 NO,  NO,  NO},
    {"SVG",  "public.svg-image",               NO,  NO,  NO},
    {"DNG",  "com.adobe.raw-image",            NO,  NO,  NO},
    {"MP4",  "public.mpeg-4",                  NO,  YES, YES},
    {"MOV",  "com.apple.quicktime-movie",      NO,  YES, YES},
    {"MKV",  "mkv",                            YES, YES, YES},
    {"WebM", "org.webmproject.webm",           NO,  YES, YES},
    {"M4V",  "com.apple.m4v-video",            NO,  YES, NO},
    {"TS",   "public.mpeg-2-transport-stream", NO,  YES, NO},
    {"AVI",  "public.avi",                     NO,  YES, NO},
    {"FLV",  "flv",                            YES, YES, NO},
};
enum { kDefFmtCount = (int)(sizeof(kDefFmts) / sizeof(kDefFmts[0])) };

static UTType *ResolveDefType(int i) {
    const LPDefFmt *f = &kDefFmts[i];
    return f->isExt ? [UTType typeWithFilenameExtension:LPS(f->idOrExt)] : [UTType typeWithIdentifier:LPS(f->idOrExt)];
}

static BOOL LPIsAppDefaultForType(UTType *type) {
    if (!type) return NO;
    NSURL *cur = [NSWorkspace.sharedWorkspace URLForApplicationToOpenContentType:type];
    NSURL *me = NSBundle.mainBundle.bundleURL;
    if (!cur || !me) return NO;
    return [cur.URLByResolvingSymlinksInPath.path isEqualToString:me.URLByResolvingSymlinksInPath.path];
}

// Applies chosen default associations sequentially (one macOS confirmation at a time, never stacked).
static void LPApplyDefaultTypesSeq(LPHost *target, NSURL *appURL, NSArray<UTType *> *types, NSUInteger idx, int okCount) {
    if (idx >= types.count) {
        LPToastOnHostMain(target, okCount > 0
            ? [NSString stringWithFormat:@"Updated %d default file %@", okCount, okCount == 1 ? @"type" : @"types"]
            : LPS("No default file associations changed"));
        return;
    }
    [NSWorkspace.sharedWorkspace setDefaultApplicationAtURL:appURL toOpenContentType:types[idx] completionHandler:^(NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            LPApplyDefaultTypesSeq(target, appURL, types, idx + 1, okCount + (err ? 0 : 1));
        });
    }];
}

LP_DIRECT_MEMBERS
@interface LPDefaultViewerController : NSObject
@property (nonatomic, weak) LPHost *host;
@property (nonatomic) NSWindow *sheet;
@property (nonatomic) NSMutableArray<NSButton *> *checks;
@property (nonatomic) NSTextField *statusLabel;
@property (nonatomic) NSButton *applyBtn;
- (void)refreshCount;
@end

@implementation LPDefaultViewerController
- (void)refreshCount {
    int n = 0;
    for (NSButton *b in _checks) if (b.enabled && b.state == NSControlStateValueOn) n++;
    _applyBtn.enabled = (n > 0);
    _statusLabel.stringValue = n > 0
        ? [NSString stringWithFormat:@"%d %@ to update · macOS asks to confirm each once", n, n == 1 ? @"format" : @"formats"]
        : LPS("Selected formats already open in Redroom");
}
- (void)checkChanged:(id)s { [self refreshCount]; }
- (void)presetHit:(NSSegmentedControl *)seg {
    NSInteger m = seg.selectedSegment;
    for (int i = 0; i < kDefFmtCount; i++) {
        NSButton *b = _checks[(NSUInteger)i];
        if (!b.enabled) continue;
        BOOL on = (m == 0) ? kDefFmts[i].common : (m == 1) ? !kDefFmts[i].isVideo : (m == 2) ? kDefFmts[i].isVideo : (m == 3);
        b.state = on ? NSControlStateValueOn : NSControlStateValueOff;
    }
    [self refreshCount];
}
- (void)cancel:(id)s { [_host.window endSheet:_sheet returnCode:NSModalResponseCancel]; }
- (void)apply:(id)s {
    NSMutableArray<UTType *> *todo = [NSMutableArray array];
    for (int i = 0; i < kDefFmtCount; i++) {
        NSButton *b = _checks[(NSUInteger)i];
        if (b.enabled && b.state == NSControlStateValueOn) {
            UTType *t = ResolveDefType(i);
            if (t && !LPIsAppDefaultForType(t)) [todo addObject:t];
        }
    }
    LPHost *target = _host;
    [_host.window endSheet:_sheet returnCode:NSModalResponseOK];
    if (todo.count) LPApplyDefaultTypesSeq(target, NSBundle.mainBundle.bundleURL, todo, 0, 0);
}
@end

static LPDefaultViewerController *activeDefCtrl;

void LPPresentDefaultViewerPrompt(LPHost *target, BOOL automatic) {
    if (!target.window) return;
    NSURL *appURL = NSBundle.mainBundle.bundleURL;
    if (!appURL || ![appURL.path hasSuffix:@".app"]) return;

    if (automatic) {
        if ([NSUserDefaults.standardUserDefaults boolForKey:@"defaultViewerPromptShown"]) return;
        if (LPIsAppDefaultForType(UTTypeJPEG) || LPIsAppDefaultForType(UTTypeMPEG4Movie)) {
            [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"defaultViewerPromptShown"];
            return;
        }
        [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"defaultViewerPromptShown"];
    }

    LPDefaultViewerController *ctrl = [LPDefaultViewerController new];
    ctrl.host = target;
    ctrl.checks = [NSMutableArray arrayWithCapacity:kDefFmtCount];
    activeDefCtrl = ctrl;

    NSWindow *sheet = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 424, 308)
                                                  styleMask:NSWindowStyleMaskTitled
                                                    backing:NSBackingStoreBuffered defer:NO];
    ctrl.sheet = sheet;
    NSView *cv = sheet.contentView;

    NSTextField *hdr = [NSTextField labelWithString:LPS("Set Redroom as Default Viewer")];
    hdr.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    hdr.frame = NSMakeRect(20, 270, 384, 22);
    [cv addSubview:hdr];

    NSTextField *sub = [NSTextField labelWithString:LPS("Pick only the formats you want. Formats already set to Redroom are skipped.")];
    sub.font = [NSFont systemFontOfSize:11.5];
    sub.textColor = NSColor.secondaryLabelColor;
    sub.frame = NSMakeRect(20, 248, 384, 18);
    [cv addSubview:sub];

    NSSegmentedControl *seg = [NSSegmentedControl segmentedControlWithLabels:@[LPS("Common"), LPS("Photos"), LPS("Videos"), LPS("All"), LPS("None")]
                                                                trackingMode:NSSegmentSwitchTrackingMomentary
                                                                      target:ctrl action:@selector(presetHit:)];
    seg.frame = NSMakeRect(20, 214, 384, 24);
    [cv addSubview:seg];

    NSTextField *pHdr = [NSTextField labelWithString:LPS("Photos")];
    pHdr.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
    pHdr.frame = NSMakeRect(20, 188, 100, 16);
    [cv addSubview:pHdr];

    NSTextField *vHdr = [NSTextField labelWithString:LPS("Videos")];
    vHdr.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
    vHdr.frame = NSMakeRect(20, 118, 100, 16);
    [cv addSubview:vHdr];

    int pi = 0, vi = 0;
    for (int i = 0; i < kDefFmtCount; i++) {
        UTType *t = ResolveDefType(i);
        BOOL already = t && LPIsAppDefaultForType(t);
        NSString *title = already ? [LPS(kDefFmts[i].name) stringByAppendingString:@" ✓"] : LPS(kDefFmts[i].name);
        NSButton *cb = [NSButton checkboxWithTitle:title target:ctrl action:@selector(checkChanged:)];
        cb.state = (already || kDefFmts[i].common) ? NSControlStateValueOn : NSControlStateValueOff;
        cb.enabled = !already && (t != nil);
        if (!kDefFmts[i].isVideo) {
            cb.frame = NSMakeRect(20 + (pi % 5) * 77, 164 - (pi / 5) * 22, 74, 18);
            pi++;
        } else {
            cb.frame = NSMakeRect(20 + (vi % 4) * 96, 94 - (vi / 4) * 22, 92, 18);
            vi++;
        }
        [cv addSubview:cb];
        [ctrl.checks addObject:cb];
    }

    NSTextField *st = [NSTextField labelWithString:@""];
    st.font = [NSFont systemFontOfSize:11.5];
    st.textColor = NSColor.secondaryLabelColor;
    st.frame = NSMakeRect(20, 44, 384, 16);
    ctrl.statusLabel = st;
    [cv addSubview:st];

    NSButton *cancel = [NSButton buttonWithTitle:automatic ? @"Not Now" : @"Cancel" target:ctrl action:@selector(cancel:)];
    cancel.frame = NSMakeRect(226, 12, 84, 28);
    cancel.keyEquivalent = @"\033";
    [cv addSubview:cancel];

    NSButton *go = [NSButton buttonWithTitle:@"Apply" target:ctrl action:@selector(apply:)];
    go.frame = NSMakeRect(318, 12, 86, 28);
    go.keyEquivalent = @"\r";
    go.bezelColor = NSColor.controlAccentColor;
    ctrl.applyBtn = go;
    [cv addSubview:go];

    [ctrl refreshCount];
    [target.window beginSheet:sheet completionHandler:^(NSModalResponse resp) { activeDefCtrl = nil; }];
}
