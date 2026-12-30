#import "Host.h"
#import <CoreServices/CoreServices.h>
#import <stdatomic.h>

NSString *LPJSON(id object) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:nil];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
}

id LPParse(NSString *json) {
    return [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
}

int64_t loupe_compare(TEXT(left), TEXT(right)) {
    @autoreleasepool {
        return [STRING(left) localizedStandardCompare:STRING(right)];
    }
}

int64_t loupe_kind(TEXT(path)) {
    BOOL dir = NO;
    if (!pathLength || ![NSFileManager.defaultManager fileExistsAtPath:STRING(path) isDirectory:&dir]) return 0;
    return dir ? 2 : 1;
}

static size_t CopyText(NSString *value, uint8_t *out, size_t capacity) {
    NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding];
    if (data.length && data.length <= capacity) memcpy(out, data.bytes, data.length);
    return data.length;
}

uint64_t loupe_read(TEXT(key), uint8_t *out, size_t capacity) {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:STRING(key)];
    return CopyText([value isKindOfClass:NSArray.class] ? LPJSON(value) : [value description], out, capacity);
}

void loupe_save(TEXT(key), TEXT(data)) {
    NSString *name = STRING(key), *value = STRING(data);
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    if ([name isEqual:@"recents"]) [prefs setObject:LPParse(value) forKey:name];
    else if ([name isEqual:@"lastOpenWasFolder"] || [name isEqual:@"includeSubfolders"])
        [prefs setBool:value.boolValue forKey:name];
    else if ([name isEqual:@"slideshowInterval"]) [prefs setDouble:value.doubleValue forKey:name];
    else [prefs setObject:value forKey:name];
}

// Launch Services can be unavailable on a mounted volume or in a
// restricted process. A failed type lookup must not discard the file stat.
static BOOL IsPhoto(NSURL *url) {
    UTType *type = nil;
    [url getResourceValue:&type forKey:NSURLContentTypeKey error:nil];
    if (type) return [type conformsToType:UTTypeImage];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return NO;
    BOOL recognized = CGImageSourceGetType(src) != NULL;
    CFRelease(src);
    return recognized;
}

static _Atomic(int64_t) latestScan;

void loupe_scan(TEXT(json), bool recursive, uint64_t limit, int64_t generation) {
    NSArray *paths = LPParse(STRING(json));
    latestScan = generation;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @autoreleasepool {
            NSMutableArray *found = [NSMutableArray array];
            NSArray *keys = @[NSURLIsRegularFileKey, NSURLCreationDateKey,
                              NSURLContentModificationDateKey];
            NSDirectoryEnumerationOptions options = NSDirectoryEnumerationSkipsHiddenFiles |
                NSDirectoryEnumerationSkipsPackageDescendants;
            if (!recursive) options |= NSDirectoryEnumerationSkipsSubdirectoryDescendants;
            NSFileManager *fm = NSFileManager.defaultManager;
            for (NSString *path in paths) {
                if (found.count >= limit || latestScan != generation) break;
                NSURL *url = [NSURL fileURLWithPath:path];
                id entries = url.hasDirectoryPath ?
                    [fm enumeratorAtURL:url includingPropertiesForKeys:keys options:options errorHandler:nil] : @[url];
                for (NSURL *entry in entries) {
                    if (latestScan != generation) return;
                    if (found.count >= limit) break;
                    @autoreleasepool {
                        NSDictionary *info = [entry resourceValuesForKeys:keys error:nil];
                        if (![info[NSURLIsRegularFileKey] boolValue] || !IsPhoto(entry)) continue;
                        NSDate *created = info[NSURLCreationDateKey], *modified = info[NSURLContentModificationDateKey];
                        [found addObject:@{@"path": entry.path.stringByStandardizingPath,
                                           @"created": @(created.timeIntervalSince1970),
                                           @"modified": @(modified.timeIntervalSince1970)}];
                    }
                }
            }
            if (latestScan != generation) return;
            NSString *data = LPJSON(found);
            dispatch_async(dispatch_get_main_queue(), ^{ LPEvent(@"scanned", data, generation); });
        }
    });
}

static FSEventStreamRef stream;
static void Changed(ConstFSEventStreamRef source, void *info, size_t count, void *paths,
                    const FSEventStreamEventFlags flags[], const FSEventStreamEventId ids[]) {
    if (source == stream) LPEvent(@"changed", @"", 0);
}

void LPStopWatch(void) {
    if (!stream) return;
    FSEventStreamStop(stream);
    FSEventStreamInvalidate(stream);
    FSEventStreamRelease(stream);
    stream = NULL;
}

void loupe_watch(TEXT(path)) {
    LPStopWatch();
    if (!pathLength) return;
    stream = FSEventStreamCreate(NULL, Changed, NULL, (__bridge CFArrayRef)@[STRING(path)],
                                 kFSEventStreamEventIdSinceNow, 0.4, kFSEventStreamCreateFlagNone);
    if (stream) {
        FSEventStreamSetDispatchQueue(stream, dispatch_get_main_queue());
        if (!FSEventStreamStart(stream)) LPStopWatch();
    }
}

uint64_t loupe_trash(TEXT(path), uint8_t *out, size_t capacity) {
    NSURL *url = [NSURL fileURLWithPath:STRING(path)], *trashed = nil;
    if (![NSFileManager.defaultManager trashItemAtURL:url resultingItemURL:&trashed error:nil]) return 0;
    return CopyText(trashed.path, out, capacity);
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
    @try {
        if (CGImageSourceGetCount(src) != 1 || !CGImageSourceGetType(src)) return false;
        NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
        int64_t tag = loupe_orientation([props[(__bridge id)kCGImagePropertyOrientation] integerValue], clockwise);
        scratch = [fm URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask
                     appropriateForURL:url create:YES error:nil];
        if (!scratch) return false;
        NSURL *temp = [scratch URLByAppendingPathComponent:url.lastPathComponent];
        CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)temp,
                                                                     CGImageSourceGetType(src), 1, NULL);
        if (!dest) return false;
        NSDictionary *options = @{(__bridge id)kCGImageDestinationOrientation: @(tag),
                                  (__bridge id)kCGImageDestinationMergeMetadata: @YES};
        BOOL copied = CGImageDestinationCopyImageSource(dest, src, (__bridge CFDictionaryRef)options, NULL);
        CFRelease(dest);
        if (!copied) return false;
        CGImageSourceRef check = CGImageSourceCreateWithURL((__bridge CFURLRef)temp, NULL);
        if (!check) return false;
        NSDictionary *updated = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(check, 0, NULL));
        CFRelease(check);
        if ([updated[(__bridge id)kCGImagePropertyOrientation] integerValue] != tag) return false;
        ok = [fm replaceItemAtURL:url withItemAtURL:temp backupItemName:nil options:0 resultingItemURL:nil error:nil];
    } @finally {
        if (scratch) [fm removeItemAtURL:scratch error:nil];
        CFRelease(src);
    }
    return ok;
}
