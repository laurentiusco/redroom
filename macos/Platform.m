#import "Window.h"
#import <CoreServices/CoreServices.h>
#import <os/lock.h>

extern BOOL LPPhotoIsVideo(NSString *uri);

static os_unfair_lock scanLock = OS_UNFAIR_LOCK_INIT;
static NSMapTable<LPHost *, NSNumber *> *scanGenerations;

int64_t LPNextScanGen(LPHost *target, int64_t gen) {
    os_unfair_lock_lock(&scanLock);
    if (!scanGenerations) scanGenerations = [NSMapTable weakToStrongObjectsMapTable];
    [scanGenerations setObject:@(gen) forKey:target];
    os_unfair_lock_unlock(&scanLock);
    return gen;
}

int64_t LPCurrentScanGen(LPHost *target) {
    os_unfair_lock_lock(&scanLock);
    NSNumber *n = [scanGenerations objectForKey:target];
    os_unfair_lock_unlock(&scanLock);
    return n ? n.longLongValue : 0;
}

BOOL LPIsVideoPath(NSString *path) {
    if (!path.length) return NO;
    if (LPIsPhotoURI(path)) return LPPhotoIsVideo(path);
    NSString *ext = path.pathExtension.lowercaseString;
    if (!ext.length) return NO;
    static NSSet<NSString *> *videoExts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        videoExts = [NSSet setWithArray:@[@"mov", @"mp4", @"m4v", @"mkv", @"avi", @"mts", @"m2ts"]];
    });
    return [videoExts containsObject:ext];
}

NSData *LPEncodePaths(NSArray<NSString *> *paths) {
    if (!paths.count) return [NSData data];
    NSMutableData *buf = [NSMutableData dataWithCapacity:paths.count * 48];
    uint8_t nul = 0;
    for (NSUInteger i = 0; i < paths.count; i++) {
        if (i > 0) [buf appendBytes:&nul length:1];
        const char *utf8 = paths[i].UTF8String;
        if (utf8) [buf appendBytes:utf8 length:strlen(utf8)];
    }
    return buf;
}

NSArray<NSString *> *LPDecodePaths(const uint8_t *bytes, size_t length) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    size_t pos = 0;
    while (pos < length) {
        const uint8_t *end = memchr(bytes + pos, 0, length - pos);
        size_t segLen = end ? (size_t)(end - (bytes + pos)) : (length - pos);
        if (segLen > 0) {
            NSString *s = [[NSString alloc] initWithBytes:bytes + pos length:segLen encoding:NSUTF8StringEncoding];
            if (s) [out addObject:s];
        }
        if (!end) break;
        pos += segLen + 1;
    }
    return out;
}

int64_t loupe_compare(TEXT(left), TEXT(right)) {
    @autoreleasepool {
        return [STRING(left) localizedStandardCompare:STRING(right)];
    }
}

int64_t loupe_kind(TEXT(path)) {
    if (!pathLength) return 0;
    NSString *p = STRING(path);
    if (LPIsPhotoURI(p)) return LPPhotoKind(p);
    BOOL dir = NO;
    if (![NSFileManager.defaultManager fileExistsAtPath:p isDirectory:&dir]) return 0;
    return dir ? 2 : 1;
}

static size_t CopyBytes(const void *bytes, size_t length, uint8_t *out, size_t capacity) {
    if (length && length <= capacity) memcpy(out, bytes, length);
    return length;
}

uint64_t loupe_read(TEXT(key), uint8_t *out, size_t capacity) {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:STRING(key)];
    if (!value) return 0;
    if ([value isKindOfClass:NSArray.class]) {
        NSData *packed = LPEncodePaths(value);
        return CopyBytes(packed.bytes, packed.length, out, capacity);
    }
    NSData *data = [[value description] dataUsingEncoding:NSUTF8StringEncoding];
    return CopyBytes(data.bytes, data.length, out, capacity);
}

void loupe_save(TEXT(key), TEXT(data)) {
    NSString *name = STRING(key);
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    if ([name isEqual:@"recents"]) {
        [prefs setObject:LPDecodePaths(data, dataLength) forKey:name];
        return;
    }
    NSString *value = STRING(data);
    if ([name isEqual:@"lastOpenWasFolder"] || [name isEqual:@"includeSubfolders"] ||
        [name isEqual:@"sortDescending"] || [name isEqual:@"showHud"])
        [prefs setBool:value.boolValue forKey:name];
    else if ([name isEqual:@"slideshowInterval"]) [prefs setDouble:value.doubleValue forKey:name];
    else [prefs setObject:value forKey:name];
}

// Cache known extension -> image/video conformance to avoid calling Launch
// Services on every file in large folders. Unknown/extensionless files still probe.
static BOOL IsMedia(NSURL *url, NSMutableDictionary<NSString *, NSNumber *> *extCache) {
    NSString *ext = url.pathExtension;
    if (ext.length) {
        NSString *lower = ext.lowercaseString;
        NSNumber *cached = extCache[lower];
        if (cached) return cached.boolValue;
        UTType *extType = [UTType typeWithFilenameExtension:lower];
        if (extType && !extType.isDynamic) {
            BOOL ok = [extType conformsToType:UTTypeImage] || [extType conformsToType:UTTypeMovie];
            extCache[lower] = @(ok);
            return ok;
        }
    }
    UTType *type = nil;
    [url getResourceValue:&type forKey:NSURLContentTypeKey error:nil];
    if (type) return [type conformsToType:UTTypeImage] || [type conformsToType:UTTypeMovie];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return NO;
    BOOL recognized = CGImageSourceGetType(src) != NULL;
    CFRelease(src);
    return recognized;
}

void loupe_scan(TEXT(packed), bool recursive, uint64_t limit, int64_t generation) {
    LPHost *target = host;
    NSArray<NSString *> *paths = LPDecodePaths(packed, packedLength);
    LPNextScanGen(target, generation);
    if (paths.count == 1 && LPIsPhotoURI(paths[0])) {
        NSString *source = paths[0];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                LPPhotoScan(source, limit, generation, ^bool { return LPCurrentScanGen(target) == generation; });
            }
        });
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSMutableData *buf = [NSMutableData dataWithCapacity:4096];
            uint32_t count = 0;
            [buf appendBytes:&count length:sizeof(count)];
            NSMutableDictionary<NSString *, NSNumber *> *extCache = [NSMutableDictionary dictionaryWithCapacity:16];
            NSArray *keys = @[NSURLIsRegularFileKey, NSURLCreationDateKey, NSURLContentModificationDateKey];
            NSDirectoryEnumerationOptions options = NSDirectoryEnumerationSkipsHiddenFiles |
                NSDirectoryEnumerationSkipsPackageDescendants;
            if (!recursive) options |= NSDirectoryEnumerationSkipsSubdirectoryDescendants;
            NSFileManager *fm = NSFileManager.defaultManager;
            for (NSString *rawPath in paths) {
                if (count >= limit || LPCurrentScanGen(target) != generation) break;
                NSString *rootPath = rawPath.stringByStandardizingPath;
                const char *rootUtf8 = rootPath.UTF8String;
                size_t rootLen = rootUtf8 ? strlen(rootUtf8) : 0;
                NSURL *url = [NSURL fileURLWithPath:rootPath];
                id entries = url.hasDirectoryPath ?
                    [fm enumeratorAtURL:url includingPropertiesForKeys:keys options:options errorHandler:nil] : @[url];
                for (NSURL *entry in entries) {
                    if (LPCurrentScanGen(target) != generation) return;
                    if (count >= limit) break;
                    @autoreleasepool {
                        NSNumber *isReg = nil;
                        [entry getResourceValue:&isReg forKey:NSURLIsRegularFileKey error:nil];
                        if (!isReg.boolValue || !IsMedia(entry, extCache)) continue;
                        NSDate *created = nil, *modified = nil;
                        [entry getResourceValue:&created forKey:NSURLCreationDateKey error:nil];
                        [entry getResourceValue:&modified forKey:NSURLContentModificationDateKey error:nil];
                        const char *utf8 = entry.path.UTF8String;
                        if (!utf8) continue;
                        if (rootLen && strncmp(utf8, "/private", 8) == 0 && strncmp(utf8 + 8, rootUtf8, rootLen) == 0)
                            utf8 += 8;
                        double cTime = created ? created.timeIntervalSince1970 : 0.0;
                        double mTime = modified ? modified.timeIntervalSince1970 : 0.0;
                        uint32_t len = (uint32_t)strlen(utf8);
                        [buf appendBytes:&cTime length:8];
                        [buf appendBytes:&mTime length:8];
                        [buf appendBytes:&len length:4];
                        [buf appendBytes:utf8 length:len];
                        count++;
                    }
                }
            }
            if (LPCurrentScanGen(target) != generation) return;
            memcpy(buf.mutableBytes, &count, sizeof(count));
            dispatch_async(dispatch_get_main_queue(), ^{ [target dispatchData:@"scanned" data:buf number:generation]; });
        }
    });
}

static void Changed(ConstFSEventStreamRef source, void *info, size_t count, void *paths,
                    const FSEventStreamEventFlags flags[], const FSEventStreamEventId ids[]) {
    LPHost *target = (__bridge LPHost *)info;
    if (target && source == target.watchStream) [target dispatch:@"changed" value:@"" number:0];
}

void LPStopWatch(void) { [host stopWatch]; }

void loupe_watch(TEXT(path)) {
    LPHost *target = host;
    [target stopWatch];
    if (!pathLength) return;
    NSString *p = STRING(path);
    if (LPIsPhotoURI(p)) { LPPhotoWatchHost(target); return; }
    FSEventStreamContext ctx = {0, (__bridge void *)target, NULL, NULL, NULL};
    FSEventStreamRef st = FSEventStreamCreate(NULL, Changed, &ctx, (__bridge CFArrayRef)@[p],
                                              kFSEventStreamEventIdSinceNow, 0.4, kFSEventStreamCreateFlagNone);
    if (st) {
        target.watchStream = st;
        FSEventStreamSetDispatchQueue(st, dispatch_get_main_queue());
        if (!FSEventStreamStart(st)) [target stopWatch];
    }
}

uint64_t loupe_trash(TEXT(path), uint8_t *out, size_t capacity) {
    NSURL *url = [NSURL fileURLWithPath:STRING(path)], *trashed = nil;
    if (![NSFileManager.defaultManager trashItemAtURL:url resultingItemURL:&trashed error:nil]) return 0;
    NSData *data = [trashed.path dataUsingEncoding:NSUTF8StringEncoding];
    return CopyBytes(data.bytes, data.length, out, capacity);
}

bool loupe_restore(TEXT(trashed), TEXT(original)) {
    return [NSFileManager.defaultManager moveItemAtPath:STRING(trashed) toPath:STRING(original) error:nil];
}

// Write into a same-volume replacement directory. Verify the new tag before
// committing, since some destinations silently ignore orientation metadata.
bool loupe_rotate(TEXT(path), bool clockwise) {
    NSURL *url = [NSURL fileURLWithPath:STRING(path)];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return false;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *scratch = nil;
    BOOL ok = NO;
    if (CGImageSourceGetCount(src) != 1 || !CGImageSourceGetType(src)) goto cleanup;
    {
        NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
        int64_t tag = loupe_orientation([props[(__bridge id)kCGImagePropertyOrientation] integerValue], clockwise);
        scratch = [fm URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask
                     appropriateForURL:url create:YES error:nil];
        if (!scratch) goto cleanup;
        NSURL *temp = [scratch URLByAppendingPathComponent:url.lastPathComponent];
        CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)temp,
                                                                     CGImageSourceGetType(src), 1, NULL);
        if (!dest) goto cleanup;
        NSDictionary *options = @{(__bridge id)kCGImageDestinationOrientation: @(tag),
                                  (__bridge id)kCGImageDestinationMergeMetadata: @YES};
        BOOL copied = CGImageDestinationCopyImageSource(dest, src, (__bridge CFDictionaryRef)options, NULL);
        CFRelease(dest);
        if (!copied) goto cleanup;
        CGImageSourceRef check = CGImageSourceCreateWithURL((__bridge CFURLRef)temp, NULL);
        if (!check) goto cleanup;
        NSDictionary *updated = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(check, 0, NULL));
        CFRelease(check);
        if ([updated[(__bridge id)kCGImagePropertyOrientation] integerValue] != tag) goto cleanup;
        ok = [fm replaceItemAtURL:url withItemAtURL:temp backupItemName:nil options:0 resultingItemURL:nil error:nil];
    }
cleanup:
    if (scratch) [fm removeItemAtURL:scratch error:nil];
    CFRelease(src);
    return ok;
}
