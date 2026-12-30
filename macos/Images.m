#import "Host.h"

@implementation LPImage
@end

#define KEY(name) ((__bridge NSString *)kCGImageProperty##name)

static NSSize Dimensions(NSDictionary *props, NSInteger *outTag) {
    CGFloat w = [props[KEY(PixelWidth)] doubleValue], h = [props[KEY(PixelHeight)] doubleValue];
    NSInteger tag = [props[KEY(Orientation)] integerValue];
    if (outTag) *outTag = tag;
    return tag >= 5 && tag <= 8 ? NSMakeSize(h, w) : NSMakeSize(w, h);
}

static CGImageSourceRef Source(NSURL *url) {
    static CFDictionaryRef options;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        options = CFBridgingRetain(@{(__bridge id)kCGImageSourceShouldCache: @NO});
    });
    return CGImageSourceCreateWithURL((__bridge CFURLRef)url, options);
}

static LPImage *DecodeSource(CGImageSourceRef src, NSURL *url, NSData *data, NSString *hintUTI, BOOL full) {
    LPImage *result = [LPImage new];
    if (src) {
        NSInteger tag = 0;
        NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
        result.pixels = Dimensions(props, &tag);
        NSString *uti = (__bridge NSString *)CGImageSourceGetType(src) ?: hintUTI;
        UTType *type = uti ? [UTType typeWithIdentifier:uti] : nil;
        if (full && [type isEqual:UTTypeGIF] && CGImageSourceGetCount(src) > 1) {
            result.image = url ? [[NSImage alloc] initWithContentsOfURL:url] : [[NSImage alloc] initWithData:data];
        } else if (result.pixels.width > 0 && result.pixels.height > 0) {
            CGImageRef cg = NULL;
            if (full && tag <= 1) {
                static CFDictionaryRef directOpts;
                static dispatch_once_t once;
                dispatch_once(&once, ^{
                    directOpts = CFBridgingRetain(@{(__bridge id)kCGImageSourceShouldCacheImmediately: @YES});
                });
                cg = CGImageSourceCreateImageAtIndex(src, 0, directOpts);
            }
            if (!cg) {
                BOOL embedded = !full && [type conformsToType:UTTypeRAWImage];
                CFStringRef key = embedded ? kCGImageSourceCreateThumbnailFromImageIfAbsent :
                                             kCGImageSourceCreateThumbnailFromImageAlways;
                CGFloat size = full ? MAX(result.pixels.width, result.pixels.height) : 360;
                NSDictionary *options = @{(__bridge id)key: @YES,
                    (__bridge id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                    (__bridge id)kCGImageSourceShouldCacheImmediately: @YES,
                    (__bridge id)kCGImageSourceThumbnailMaxPixelSize: @(size)};
                cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)options);
            }
            if (cg) {
                NSSize pixels = NSMakeSize(CGImageGetWidth(cg), CGImageGetHeight(cg));
                result.image = [[NSImage alloc] initWithCGImage:cg size:pixels];
                if (full) result.pixels = pixels;
                CGImageRelease(cg);
            }
        }
    }
    if (!result.image) {
        result.image = url ? [[NSImage alloc] initWithContentsOfURL:url] : [[NSImage alloc] initWithData:data];
        if (!result.image.isValid) return nil;
        NSImageRep *rep = result.image.representations.firstObject;
        result.pixels = rep.pixelsWide > 0 && rep.pixelsHigh > 0 ?
            NSMakeSize(rep.pixelsWide, rep.pixelsHigh) : result.image.size;
    }
    return result;
}

LPImage *LPDecodeData(NSData *data, NSString *uti) {
    static CFDictionaryRef options;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        options = CFBridgingRetain(@{(__bridge id)kCGImageSourceShouldCache: @NO});
    });
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)data, options);
    LPImage *res = DecodeSource(src, nil, data, uti, YES);
    if (src) CFRelease(src);
    return res;
}

static LPImage *Decode(NSString *path, BOOL full) {
    if (LPIsPhotoURI(path)) return LPPhotoDecode(path, full);
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef src = Source(url);
    LPImage *result = DecodeSource(src, url, nil, nil, full);
    if (src) CFRelease(src);
    return result;
}

@interface LPRequest : NSObject
@property NSBlockOperation *op;
@property NSMutableArray *callbacks;
@end
@implementation LPRequest
@end

// Separate queues prevent sidebar thumbnail floods from stalling full-res
// decodes for the active photo. Stale operations are canceled before decode.
@implementation LPImages {
    NSCache<NSString *, LPImage *> *_thumbs;
    NSMutableDictionary<NSString *, LPImage *> *_full;
    NSMutableDictionary<NSString *, LPRequest *> *_pending;
    NSOperationQueue *_fullQueue;
    NSOperationQueue *_thumbQueue;
    NSArray<NSString *> *_nearby;
}

- (instancetype)init {
    if ((self = [super init])) {
        _thumbs = [NSCache new];
        _thumbs.countLimit = 3000;
        _thumbs.totalCostLimit = 256 * 1024 * 1024;
        _full = [NSMutableDictionary dictionaryWithCapacity:4];
        _pending = [NSMutableDictionary dictionary];
        _fullQueue = [NSOperationQueue new];
        _fullQueue.qualityOfService = NSQualityOfServiceUserInteractive;
        _fullQueue.maxConcurrentOperationCount = 2;
        _thumbQueue = [NSOperationQueue new];
        _thumbQueue.qualityOfService = NSQualityOfServiceUserInitiated;
        NSUInteger cores = NSProcessInfo.processInfo.activeProcessorCount;
        _thumbQueue.maxConcurrentOperationCount = MAX((NSUInteger)2, MIN((NSUInteger)6, cores));
    }
    return self;
}

- (LPImage *)cached:(NSString *)path full:(BOOL)full {
    return full ? _full[path] : [_thumbs objectForKey:path];
}

- (id)request:(NSString *)path full:(BOOL)full priority:(NSOperationQueuePriority)priority
   completion:(void (^)(LPImage *))completion {
    if (!path.length) return nil;
    LPImage *hit = [self cached:path full:full];
    if (hit) { if (completion) completion(hit); return nil; }
    NSString *key = full ? [@"full:" stringByAppendingString:path] : path;
    id token = completion ? [completion copy] : nil;
    LPRequest *req = _pending[key];
    if (req) {
        if (token) [req.callbacks addObject:token];
        if (priority > req.op.queuePriority) req.op.queuePriority = priority;
        return token;
    }
    req = [LPRequest new];
    req.callbacks = [NSMutableArray array];
    if (token) [req.callbacks addObject:token];
    _pending[key] = req;
    __weak NSBlockOperation *weakOp;
    NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:^{
        if (weakOp.isCancelled) return;
        @autoreleasepool {
            LPImage *result = Decode(path, full);
            if (weakOp.isCancelled) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_pending[key] != req) return;
                [self->_pending removeObjectForKey:key];
                if (result && full && [self->_nearby containsObject:path]) self->_full[path] = result;
                if (result && !full) {
                    NSSize s = result.image.size;
                    [self->_thumbs setObject:result forKey:path cost:(NSUInteger)(s.width * s.height * 4)];
                }
                for (void (^callback)(LPImage *) in req.callbacks) callback(result);
            });
        }
    }];
    weakOp = op;
    op.queuePriority = priority;
    req.op = op;
    [full ? _fullQueue : _thumbQueue addOperation:op];
    return token;
}

- (void)cancelThumbnail:(NSString *)path token:(id)token {
    if (!path.length || !token) return;
    LPRequest *req = _pending[path];
    if (!req) return;
    [req.callbacks removeObjectIdenticalTo:token];
    if (!req.callbacks.count) {
        [req.op cancel];
        [_pending removeObjectForKey:path];
    }
}

- (void)invalidate:(NSString *)path {
    [_thumbs removeObjectForKey:path];
    [_full removeObjectForKey:path];
    NSString *fullKey = [@"full:" stringByAppendingString:path];
    [_pending[path].op cancel];
    [_pending removeObjectForKey:path];
    [_pending[fullKey].op cancel];
    [_pending removeObjectForKey:fullKey];
}

- (void)keepFull:(NSArray<NSString *> *)paths {
    _nearby = paths;
    for (NSString *key in _full.allKeys) {
        if (![paths containsObject:key]) [_full removeObjectForKey:key];
    }
    for (NSString *key in _pending.allKeys) {
        if ([key hasPrefix:@"full:"]) {
            NSString *path = [key substringFromIndex:5];
            if (![paths containsObject:path]) {
                [_pending[key].op cancel];
                [_pending removeObjectForKey:key];
            }
        }
    }
}
@end

static void AppendStr(NSMutableData *buf, NSString *text) {
    const char *utf8 = text.length ? text.UTF8String : "";
    uint32_t len = text.length ? (uint32_t)strlen(utf8) : 0;
    [buf appendBytes:&len length:sizeof(len)];
    if (len) [buf appendBytes:utf8 length:len];
}

static NSData *PackMetadata(NSString *path, NSString *displayName, NSString *kind,
                            NSDictionary *props, NSUInteger fallbackW, NSUInteger fallbackH,
                            NSNumber *byteSize, NSDate *created, NSDate *modified,
                            BOOL hasFallbackGPS, double fbLat, double fbLon) {
    static NSDateFormatter *exifFmt, *displayFmt;
    static NSByteCountFormatter *byteFmt;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        exifFmt = [NSDateFormatter new];
        exifFmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        exifFmt.dateFormat = @"yyyy:MM:dd HH:mm:ss";
        displayFmt = [NSDateFormatter new];
        displayFmt.dateStyle = NSDateFormatterMediumStyle;
        displayFmt.timeStyle = NSDateFormatterShortStyle;
        byteFmt = [NSByteCountFormatter new];
        byteFmt.countStyle = NSByteCountFormatterCountStyleFile;
    });
    NSSize size = Dimensions(props, NULL);
    if (size.width <= 0 || size.height <= 0) size = NSMakeSize(fallbackW, fallbackH);
    NSDictionary *exif = props[KEY(ExifDictionary)], *tiff = props[KEY(TIFFDictionary)], *gps = props[KEY(GPSDictionary)];
    NSString *taken = exif[KEY(ExifDateTimeOriginal)];
    if (taken.length) {
        NSDate *date = [exifFmt dateFromString:taken];
        if (date) taken = [displayFmt stringFromDate:date];
    }
    NSString *bytes = byteSize ? [byteFmt stringFromByteCount:byteSize.longLongValue] : @"";

    BOOL hasExifGPS = gps[KEY(GPSLatitude)] && gps[KEY(GPSLongitude)];
    double lat = hasExifGPS ? [gps[KEY(GPSLatitude)] doubleValue] : (hasFallbackGPS ? fabs(fbLat) : 0.0);
    double lon = hasExifGPS ? [gps[KEY(GPSLongitude)] doubleValue] : (hasFallbackGPS ? fabs(fbLon) : 0.0);
    BOOL isSouth = hasExifGPS ? [gps[KEY(GPSLatitudeRef)] isEqual:@"S"] : (hasFallbackGPS && fbLat < 0);
    BOOL isWest = hasExifGPS ? [gps[KEY(GPSLongitudeRef)] isEqual:@"W"] : (hasFallbackGPS && fbLon < 0);

    NSMutableData *buf = [NSMutableData dataWithCapacity:512];
    uint64_t width = (uint64_t)size.width;
    uint64_t height = (uint64_t)size.height;
    uint64_t iso = (uint64_t)[[exif[KEY(ExifISOSpeedRatings)] firstObject] unsignedLongLongValue];
    double focal = [exif[KEY(ExifFocalLength)] doubleValue];
    double aperture = [exif[KEY(ExifFNumber)] doubleValue];
    double seconds = [exif[KEY(ExifExposureTime)] doubleValue];
    uint8_t flags = ((hasExifGPS || hasFallbackGPS) ? 1 : 0) | (isSouth ? 2 : 0) | (isWest ? 4 : 0);
    [buf appendBytes:&width length:8];
    [buf appendBytes:&height length:8];
    [buf appendBytes:&iso length:8];
    [buf appendBytes:&focal length:8];
    [buf appendBytes:&aperture length:8];
    [buf appendBytes:&seconds length:8];
    [buf appendBytes:&lat length:8];
    [buf appendBytes:&lon length:8];
    [buf appendBytes:&flags length:1];
    AppendStr(buf, path);
    AppendStr(buf, displayName);
    AppendStr(buf, kind);
    AppendStr(buf, bytes);
    AppendStr(buf, created ? [displayFmt stringFromDate:created] : @"");
    AppendStr(buf, modified ? [displayFmt stringFromDate:modified] : @"");
    AppendStr(buf, props[KEY(ProfileName)]);
    AppendStr(buf, taken);
    AppendStr(buf, tiff[KEY(TIFFMake)]);
    AppendStr(buf, tiff[KEY(TIFFModel)]);
    AppendStr(buf, exif[KEY(ExifLensModel)]);
    return buf;
}

NSData *LPPackPhotoMetadata(NSString *uri, NSString *name, NSData *rawData, NSString *uti,
                            NSUInteger pixelWidth, NSUInteger pixelHeight,
                            NSDate *created, NSDate *modified,
                            BOOL hasGPS, double lat, double lon) {
    CGImageSourceRef src = rawData.length ? CGImageSourceCreateWithData((__bridge CFDataRef)rawData, NULL) : NULL;
    NSDictionary *props = src ? CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL)) : nil;
    NSString *srcUTI = src ? (__bridge NSString *)CGImageSourceGetType(src) : nil;
    if (src) CFRelease(src);
    UTType *type = (srcUTI ?: uti) ? [UTType typeWithIdentifier:(srcUTI ?: uti)] : nil;
    NSString *kind = type.localizedDescription ?: name.pathExtension.uppercaseString;
    NSNumber *size = rawData.length ? @(rawData.length) : nil;
    return PackMetadata(uri, name, kind, props, pixelWidth, pixelHeight, size, created, modified, hasGPS, lat, lon);
}

// Dedicated serial metadata queue lets us reuse ICU formatters safely.
static NSData *Metadata(NSString *path) {
    if (LPIsPhotoURI(path)) return LPPhotoMetadata(path);
    NSURL *url = [NSURL fileURLWithPath:path];
    NSDictionary *file = [url resourceValuesForKeys:@[NSURLLocalizedTypeDescriptionKey,
        NSURLFileSizeKey, NSURLCreationDateKey, NSURLContentModificationDateKey] error:nil];
    NSString *kind = file[NSURLLocalizedTypeDescriptionKey] ?: url.pathExtension.uppercaseString;
    CGImageSourceRef src = Source(url);
    NSDictionary *props = src ? CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL)) : nil;
    if (src) CFRelease(src);
    return PackMetadata(path, @"", kind, props, 0, 0,
                        file[NSURLFileSizeKey], file[NSURLCreationDateKey], file[NSURLContentModificationDateKey],
                        NO, 0.0, 0.0);
}

void loupe_metadata(TEXT(file), int64_t ticket) {
    static dispatch_queue_t metaQueue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        metaQueue = dispatch_queue_create("app.loupe.metadata",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
    });
    NSString *path = STRING(file);
    dispatch_async(metaQueue, ^{
        @autoreleasepool {
            NSData *data = Metadata(path);
            dispatch_async(dispatch_get_main_queue(), ^{ LPEventData(@"metadata", data, ticket); });
        }
    });
}
