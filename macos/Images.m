#import "Host.h"

@implementation LPImage
@end

#define KEY(name) ((__bridge NSString *)kCGImageProperty##name)

static NSSize Dimensions(NSDictionary *props) {
    CGFloat w = [props[KEY(PixelWidth)] doubleValue], h = [props[KEY(PixelHeight)] doubleValue];
    NSInteger tag = [props[KEY(Orientation)] integerValue];
    return tag >= 5 && tag <= 8 ? NSMakeSize(h, w) : NSMakeSize(w, h);
}

static CGImageSourceRef Source(NSURL *url) {
    NSDictionary *options = @{(__bridge id)kCGImageSourceShouldCache: @NO};
    return CGImageSourceCreateWithURL((__bridge CFURLRef)url, (__bridge CFDictionaryRef)options);
}

static LPImage *Decode(NSString *path, BOOL full) {
    NSURL *url = [NSURL fileURLWithPath:path];
    CGImageSourceRef src = Source(url);
    LPImage *result = [LPImage new];
    if (src) {
        result.pixels = Dimensions(CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL)));
        NSString *uti = (__bridge NSString *)CGImageSourceGetType(src);
        UTType *type = uti ? [UTType typeWithIdentifier:uti] : nil;
        if (full && [type isEqual:UTTypeGIF] && CGImageSourceGetCount(src) > 1) {
            result.image = [[NSImage alloc] initWithContentsOfURL:url];
        } else if (result.pixels.width > 0 && result.pixels.height > 0) {
            BOOL embedded = !full && [type conformsToType:UTTypeRAWImage];
            CFStringRef key = embedded ? kCGImageSourceCreateThumbnailFromImageIfAbsent :
                                         kCGImageSourceCreateThumbnailFromImageAlways;
            CGFloat size = full ? MAX(result.pixels.width, result.pixels.height) : 360;
            NSDictionary *options = @{(__bridge id)key: @YES,
                (__bridge id)kCGImageSourceCreateThumbnailWithTransform: @YES,
                (__bridge id)kCGImageSourceShouldCacheImmediately: @YES,
                (__bridge id)kCGImageSourceThumbnailMaxPixelSize: @(size)};
            CGImageRef cg = CGImageSourceCreateThumbnailAtIndex(src, 0, (__bridge CFDictionaryRef)options);
            if (cg) {
                NSSize pixels = NSMakeSize(CGImageGetWidth(cg), CGImageGetHeight(cg));
                result.image = [[NSImage alloc] initWithCGImage:cg size:pixels];
                if (full) result.pixels = pixels;
                CGImageRelease(cg);
            }
        }
        CFRelease(src);
    }
    if (!result.image) {
        result.image = [[NSImage alloc] initWithContentsOfURL:url];
        if (!result.image.isValid) return nil;
        NSImageRep *rep = result.image.representations.firstObject;
        result.pixels = rep.pixelsWide > 0 && rep.pixelsHigh > 0 ?
            NSMakeSize(rep.pixelsWide, rep.pixelsHigh) : result.image.size;
    }
    return result;
}

// Only decoding runs off the main thread. Each pending request has a unique
// completion list. Invalidating it makes late results harmless, even on undo.
@implementation LPImages {
    NSCache<NSString *, LPImage *> *_thumbs;
    NSMutableDictionary<NSString *, LPImage *> *_full;
    NSMutableDictionary<NSString *, NSMutableArray *> *_pending;
    NSOperationQueue *_queue;
    NSArray<NSString *> *_nearby;
}

- (instancetype)init {
    if ((self = [super init])) {
        _thumbs = [NSCache new];
        _thumbs.countLimit = 3000;
        _thumbs.totalCostLimit = 256 * 1024 * 1024;
        _full = [NSMutableDictionary dictionary];
        _pending = [NSMutableDictionary dictionary];
        _queue = [NSOperationQueue new];
        _queue.qualityOfService = NSQualityOfServiceUserInitiated;
        _queue.maxConcurrentOperationCount = 5;
    }
    return self;
}

- (LPImage *)cached:(NSString *)path full:(BOOL)full {
    return full ? _full[path] : [_thumbs objectForKey:path];
}

- (void)request:(NSString *)path full:(BOOL)full priority:(NSOperationQueuePriority)priority
     completion:(void (^)(LPImage *))completion {
    if (!path.length) return;
    LPImage *hit = [self cached:path full:full];
    if (hit) { if (completion) completion(hit); return; }
    NSString *key = full ? [@"full:" stringByAppendingString:path] : path;
    NSMutableArray *callbacks = _pending[key];
    if (callbacks) { if (completion) [callbacks addObject:completion]; return; }
    callbacks = [NSMutableArray array];
    if (completion) [callbacks addObject:completion];
    _pending[key] = callbacks;
    NSBlockOperation *op = [NSBlockOperation blockOperationWithBlock:^{
        @autoreleasepool {
            LPImage *result = Decode(path, full);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_pending[key] != callbacks) return;
                [self->_pending removeObjectForKey:key];
                if (result && full && [self->_nearby containsObject:path]) self->_full[path] = result;
                if (result && !full) {
                    NSSize s = result.image.size;
                    [self->_thumbs setObject:result forKey:path cost:(NSUInteger)(s.width * s.height * 4)];
                }
                for (void (^callback)(LPImage *) in callbacks) callback(result);
            });
        }
    }];
    op.queuePriority = priority;
    [_queue addOperation:op];
}

- (void)invalidate:(NSString *)path {
    [_thumbs removeObjectForKey:path];
    [_full removeObjectForKey:path];
    [_pending removeObjectForKey:path];
    [_pending removeObjectForKey:[@"full:" stringByAppendingString:path]];
}

- (void)keepFull:(NSArray<NSString *> *)paths {
    _nearby = paths;
    for (NSString *key in _full.allKeys) if (![paths containsObject:key]) [_full removeObjectForKey:key];
}
@end

static NSString *DateLabel(NSDate *date) {
    return date ? [NSDateFormatter localizedStringFromDate:date dateStyle:NSDateFormatterMediumStyle
                                                 timeStyle:NSDateFormatterShortStyle] : @"";
}

// Foundation handles localized dates and file sizes. Blood formats and
// groups the EXIF values for the inspector.
static NSDictionary *Metadata(NSString *path) {
    NSURL *url = [NSURL fileURLWithPath:path];
    NSString *kind = nil;
    [url getResourceValue:&kind forKey:NSURLLocalizedTypeDescriptionKey error:nil];
    NSDictionary *file = [url resourceValuesForKeys:@[NSURLFileSizeKey,
        NSURLCreationDateKey, NSURLContentModificationDateKey] error:nil];
    CGImageSourceRef src = Source(url);
    NSDictionary *props = src ? CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL)) : nil;
    if (src) CFRelease(src);
    NSSize size = Dimensions(props);
    NSDictionary *exif = props[KEY(ExifDictionary)], *tiff = props[KEY(TIFFDictionary)], *gps = props[KEY(GPSDictionary)];
    NSString *taken = exif[KEY(ExifDateTimeOriginal)];
    if (taken) {
        NSDateFormatter *format = [NSDateFormatter new];
        format.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        format.dateFormat = @"yyyy:MM:dd HH:mm:ss";
        NSDate *date = [format dateFromString:taken];
        if (date) taken = DateLabel(date);
    }
    NSString *bytes = file[NSURLFileSizeKey] ?
        [NSByteCountFormatter stringFromByteCount:[file[NSURLFileSizeKey] longLongValue] countStyle:NSByteCountFormatterCountStyleFile] : @"";
    return @{@"path": path, @"kind": kind ?: url.pathExtension.uppercaseString,
        @"width": @((NSInteger)size.width), @"height": @((NSInteger)size.height), @"size": bytes,
        @"created": DateLabel(file[NSURLCreationDateKey]), @"modified": DateLabel(file[NSURLContentModificationDateKey]),
        @"profile": props[KEY(ProfileName)] ?: @"", @"taken": taken ?: @"",
        @"make": tiff[KEY(TIFFMake)] ?: @"", @"model": tiff[KEY(TIFFModel)] ?: @"",
        @"lens": exif[KEY(ExifLensModel)] ?: @"", @"focal": exif[KEY(ExifFocalLength)] ?: @0,
        @"aperture": exif[KEY(ExifFNumber)] ?: @0, @"seconds": exif[KEY(ExifExposureTime)] ?: @0,
        @"iso": [exif[KEY(ExifISOSpeedRatings)] firstObject] ?: @0,
        @"gps": @((BOOL)(gps[KEY(GPSLatitude)] && gps[KEY(GPSLongitude)])),
        @"lat": gps[KEY(GPSLatitude)] ?: @0, @"lon": gps[KEY(GPSLongitude)] ?: @0,
        @"south": @([gps[KEY(GPSLatitudeRef)] isEqual:@"S"]), @"west": @([gps[KEY(GPSLongitudeRef)] isEqual:@"W"])};
}

void loupe_metadata(TEXT(file), int64_t ticket) {
    NSString *path = STRING(file);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            NSString *data = LPJSON(Metadata(path));
            dispatch_async(dispatch_get_main_queue(), ^{ LPEvent(@"metadata", data, ticket); });
        }
    });
}
