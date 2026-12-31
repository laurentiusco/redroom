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

BOOL LPIsStreamURL(NSString *path) {
    return [path hasPrefix:@"http://"] || [path hasPrefix:@"https://"];
}

BOOL LPIsVideoPath(NSString *path) {
    if (!path.length) return NO;
    if (LPIsStreamURL(path)) return YES;
    if (LPIsPhotoURI(path)) return LPPhotoIsVideo(path);
    NSString *ext = path.pathExtension.lowercaseString;
    if (!ext.length) return NO;
    static NSSet<NSString *> *videoExts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        videoExts = [NSSet setWithArray:@[@"mov", @"mp4", @"m4v", @"mkv", @"webm", @"ts", @"m2ts", @"avi", @"flv"]];
    });
    return [videoExts containsObject:ext];
}

BOOL LPIsAudioPath(NSString *path) {
    if (!path.length || LPIsPhotoURI(path) || LPIsStreamURL(path)) return NO;
    NSString *ext = path.pathExtension.lowercaseString;
    if (!ext.length) return NO;
    static NSSet<NSString *> *audioExts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        audioExts = [NSSet setWithArray:@[@"mp3", @"m4a", @"flac", @"wav", @"aiff", @"aif", @"aac", @"ogg", @"opus", @"oga", @"caf", @"alac"]];
    });
    return [audioExts containsObject:ext];
}

BOOL LPIsMediaPlaybackPath(NSString *path) {
    return LPIsVideoPath(path) || LPIsAudioPath(path);
}

BOOL LPIsDemuxedPath(NSString *path) {
    if (!path.length || LPIsPhotoURI(path) || LPIsStreamURL(path)) return NO;
    NSString *ext = path.pathExtension.lowercaseString;
    static NSSet<NSString *> *demuxExts;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        demuxExts = [NSSet setWithArray:@[@"mkv", @"webm", @"ts", @"m2ts", @"avi", @"flv", @"ogg", @"opus", @"oga"]];
    });
    return [demuxExts containsObject:ext];
}

BOOL LPIsMKVPath(NSString *path) {
    return LPIsDemuxedPath(path);
}

BOOL LPIsSVGPath(NSString *path) {
    if (!path.length || LPIsPhotoURI(path)) return NO;
    if ([path.pathExtension.lowercaseString isEqualToString:@"svg"]) return YES;
    UTType *type = nil;
    [[NSURL fileURLWithPath:path] getResourceValue:&type forKey:NSURLContentTypeKey error:nil];
    return type && [type conformsToType:UTTypeSVG];
}

BOOL LPCanReadDiskFile(NSString *path) {
    if (!path.length || LPIsPhotoURI(path)) return NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    return [fm fileExistsAtPath:path isDirectory:&isDir] && !isDir && [fm isReadableFileAtPath:path];
}

BOOL LPCanModifyDiskFile(NSString *path) {
    if (!LPCanReadDiskFile(path)) return NO;
    return [NSFileManager.defaultManager isWritableFileAtPath:path.stringByDeletingLastPathComponent];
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

int64_t redroom_compare(TEXT(left), TEXT(right)) {
    @autoreleasepool {
        return [STRING(left) localizedStandardCompare:STRING(right)];
    }
}

int64_t redroom_kind(TEXT(path)) {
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

uint64_t redroom_read(TEXT(key), uint8_t *out, size_t capacity) {
    id value = [NSUserDefaults.standardUserDefaults objectForKey:STRING(key)];
    if (!value) return 0;
    if ([value isKindOfClass:NSArray.class]) {
        NSData *packed = LPEncodePaths(value);
        return CopyBytes(packed.bytes, packed.length, out, capacity);
    }
    NSData *data = [[value description] dataUsingEncoding:NSUTF8StringEncoding];
    return CopyBytes(data.bytes, data.length, out, capacity);
}

void redroom_save(TEXT(key), TEXT(data)) {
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
        static NSSet<NSString *> *extraExts;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            extraExts = [NSSet setWithArray:@[@"mkv", @"webm", @"ts", @"m2ts", @"avi", @"flv", @"ogg", @"opus", @"oga", @"flac"]];
        });
        if ([extraExts containsObject:lower]) {
            extCache[lower] = @YES;
            return YES;
        }
        UTType *extType = [UTType typeWithFilenameExtension:lower];
        if (extType && !extType.isDynamic) {
            BOOL ok = [extType conformsToType:UTTypeImage] || [extType conformsToType:UTTypeMovie] ||
                      [extType conformsToType:UTTypeAudio];
            extCache[lower] = @(ok);
            return ok;
        }
    }
    UTType *type = nil;
    [url getResourceValue:&type forKey:NSURLContentTypeKey error:nil];
    if (type) return [type conformsToType:UTTypeImage] || [type conformsToType:UTTypeMovie] ||
                     [type conformsToType:UTTypeAudio];
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return NO;
    BOOL recognized = CGImageSourceGetType(src) != NULL;
    CFRelease(src);
    return recognized;
}

void redroom_scan(TEXT(packed), bool recursive, uint64_t limit, int64_t generation) {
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

void redroom_watch(TEXT(path)) {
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

uint64_t redroom_trash(TEXT(path), uint8_t *out, size_t capacity) {
    NSURL *url = [NSURL fileURLWithPath:STRING(path)], *trashed = nil;
    if (![NSFileManager.defaultManager trashItemAtURL:url resultingItemURL:&trashed error:nil]) return 0;
    NSData *data = [trashed.path dataUsingEncoding:NSUTF8StringEncoding];
    return CopyBytes(data.bytes, data.length, out, capacity);
}

bool redroom_restore(TEXT(trashed), TEXT(original)) {
    NSString *src = STRING(trashed), *dst = STRING(original);
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:dst]) return [fm moveItemAtPath:src toPath:dst error:nil];
    NSURL *srcURL = [NSURL fileURLWithPath:src], *dstURL = [NSURL fileURLWithPath:dst];
    if ([fm replaceItemAtURL:dstURL withItemAtURL:srcURL backupItemName:nil options:0 resultingItemURL:nil error:nil])
        return true;
    NSURL *scratch = [fm URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask
                       appropriateForURL:dstURL create:YES error:nil];
    if (!scratch) return false;
    NSURL *tmp = [scratch URLByAppendingPathComponent:dstURL.lastPathComponent];
    BOOL ok = [fm copyItemAtURL:srcURL toURL:tmp error:nil] &&
              [fm replaceItemAtURL:dstURL withItemAtURL:tmp backupItemName:nil options:0 resultingItemURL:nil error:nil];
    [fm removeItemAtURL:scratch error:nil];
    if (ok) [fm removeItemAtURL:srcURL error:nil];
    return ok;
}

static NSString *FormatSVGNum(double v) {
    if (fabs(v) < 1e-9) v = 0.0;
    char buf[64];
    snprintf(buf, sizeof(buf), "%.4f", v);
    char *dot = strchr(buf, '.');
    if (dot) {
        char *end = buf + strlen(buf) - 1;
        while (end > dot && *end == '0') *end-- = '\0';
        if (end == dot) *end = '\0';
    }
    return [NSString stringWithUTF8String:buf];
}

static void SetXMLAttr(NSXMLElement *el, NSString *name, NSString *value) {
    NSXMLNode *existing = [el attributeForName:name];
    if (existing) existing.stringValue = value;
    else [el addAttribute:[NSXMLNode attributeWithName:name stringValue:value]];
}

static BOOL ParseSVGLength(NSString *raw, double *outPx) {
    if (!raw.length) return NO;
    NSString *s = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!s.length) return NO;
    const char *c = s.UTF8String;
    char *end = NULL;
    double val = strtod(c, &end);
    if (end == c || !isfinite(val) || val <= 0.0) return NO;
    while (*end == ' ' || *end == '\t') end++;
    NSString *unit = [[NSString stringWithUTF8String:end] lowercaseString];
    double scale = 1.0;
    if (!unit.length || [unit isEqualToString:@"px"]) scale = 1.0;
    else if ([unit isEqualToString:@"pt"]) scale = 96.0 / 72.0;
    else if ([unit isEqualToString:@"pc"]) scale = 16.0;
    else if ([unit isEqualToString:@"in"]) scale = 96.0;
    else if ([unit isEqualToString:@"cm"]) scale = 96.0 / 2.54;
    else if ([unit isEqualToString:@"mm"]) scale = 96.0 / 25.4;
    else return NO;
    *outPx = val * scale;
    return YES;
}

static BOOL ParseSVGViewBox(NSString *raw, double *x0, double *y0, double *w, double *h) {
    if (!raw.length) return NO;
    const char *p = raw.UTF8String;
    double vals[4];
    for (int i = 0; i < 4; i++) {
        while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r' || *p == ',') p++;
        char *end = NULL;
        vals[i] = strtod(p, &end);
        if (end == p || !isfinite(vals[i])) return NO;
        p = end;
    }
    while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') p++;
    if (*p != '\0' || vals[2] <= 0.0 || vals[3] <= 0.0) return NO;
    *x0 = vals[0]; *y0 = vals[1]; *w = vals[2]; *h = vals[3];
    return YES;
}

static NSXMLElement *FindSVGRotateWrapper(NSXMLElement *root) {
    for (NSXMLNode *child in root.children) {
        if (child.kind == NSXMLElementKind) {
            NSXMLElement *el = (NSXMLElement *)child;
            if ([el.localName.lowercaseString isEqualToString:@"g"] &&
                ([el attributeForName:@"data-redroom-orient"] ||
                 [el attributeForName:@"data-loupe-orient"] ||
                 [el attributeForName:@"data-loupe-rotate"]))
                return el;
        }
    }
    return nil;
}

static BOOL ExtractSVGBounds(NSXMLElement *root, double *x0, double *y0, double *w, double *h,
                             BOOL *hadViewBox, NSString **origVB, int *curOrient, NSXMLElement **outWrapper) {
    if (!root || ![root.localName.lowercaseString isEqualToString:@"svg"]) return NO;
    NSXMLElement *wrapper = FindSVGRotateWrapper(root);
    if (wrapper) {
        int o = 0;
        NSXMLNode *oAttr = [wrapper attributeForName:@"data-redroom-orient"] ?: [wrapper attributeForName:@"data-loupe-orient"];
        if (oAttr) {
            o = oAttr.stringValue.intValue;
        } else {
            int a = [[wrapper attributeForName:@"data-loupe-rotate"].stringValue intValue];
            o = (a == 90) ? 6 : (a == 180) ? 3 : (a == 270) ? 8 : 0;
        }
        NSString *saved = ([wrapper attributeForName:@"data-redroom-viewbox"] ?: [wrapper attributeForName:@"data-loupe-viewbox"]).stringValue;
        if (o >= 2 && o <= 8 && saved.length) {
            BOOL had = ![saved hasPrefix:@"none:"];
            NSString *vb = had ? saved : [saved substringFromIndex:5];
            if (ParseSVGViewBox(vb, x0, y0, w, h)) {
                *hadViewBox = had;
                *origVB = vb;
                *curOrient = o;
                *outWrapper = wrapper;
                return YES;
            }
        }
        return NO;
    }
    *curOrient = 1;
    *outWrapper = nil;
    NSXMLNode *vbAttr = [root attributeForName:@"viewBox"];
    if (vbAttr && ParseSVGViewBox(vbAttr.stringValue, x0, y0, w, h)) {
        *hadViewBox = YES;
        *origVB = vbAttr.stringValue;
        return YES;
    }
    double pw = 0, ph = 0;
    if (ParseSVGLength([root attributeForName:@"width"].stringValue, &pw) &&
        ParseSVGLength([root attributeForName:@"height"].stringValue, &ph)) {
        *x0 = 0; *y0 = 0; *w = pw; *h = ph;
        *hadViewBox = NO;
        *origVB = [NSString stringWithFormat:@"0 0 %@ %@", FormatSVGNum(pw), FormatSVGNum(ph)];
        return YES;
    }
    return NO;
}

static BOOL IsSVGNonDrawableTag(NSString *localName) {
    NSString *tag = localName.lowercaseString;
    return [tag isEqualToString:@"defs"] || [tag isEqualToString:@"title"] ||
           [tag isEqualToString:@"desc"] || [tag isEqualToString:@"metadata"] ||
           [tag isEqualToString:@"style"];
}

static BOOL CanRotateSVG(NSURL *url) {
    NSXMLDocument *doc = [[NSXMLDocument alloc] initWithContentsOfURL:url options:NSXMLNodePreserveAll error:nil];
    if (!doc) return NO;
    double x0, y0, w, h;
    BOOL hadVB = NO;
    NSString *origVB = nil;
    int orient = 1;
    NSXMLElement *wrapper = nil;
    return ExtractSVGBounds(doc.rootElement, &x0, &y0, &w, &h, &hadVB, &origVB, &orient, &wrapper);
}

// Unified 8-state D4 dihedral transform matching EXIF orientation 1..8.
// op: 0 = rotate CCW, 1 = rotate CW, 2 = flip H, 3 = flip V.
static bool TransformSVG(NSURL *url, int op) {
    NSXMLDocument *doc = [[NSXMLDocument alloc] initWithContentsOfURL:url options:NSXMLNodePreserveAll error:nil];
    if (!doc) return false;
    NSXMLElement *root = doc.rootElement;
    double x0 = 0, y0 = 0, w = 0, h = 0;
    BOOL hadVB = NO;
    NSString *origVB = nil;
    int curOrient = 1;
    NSXMLElement *wrapper = nil;
    if (!ExtractSVGBounds(root, &x0, &y0, &w, &h, &hadVB, &origVB, &curOrient, &wrapper)) return false;

    int nextOrient = (op < 2) ? (int)redroom_orientation(curOrient, op == 1)
                              : (int)redroom_flip_orientation(curOrient, op == 2);

    // Swap width and height whenever transposition parity changes (states 5..8 are transposed).
    if ((curOrient >= 5) != (nextOrient >= 5)) {
        NSXMLNode *wAttr = [root attributeForName:@"width"];
        NSXMLNode *hAttr = [root attributeForName:@"height"];
        if (wAttr && hAttr) {
            NSString *ws = wAttr.stringValue;
            wAttr.stringValue = hAttr.stringValue;
            hAttr.stringValue = ws;
        } else if (wAttr) {
            NSString *ws = wAttr.stringValue;
            [root removeAttributeForName:@"width"];
            SetXMLAttr(root, @"height", ws);
        } else if (hAttr) {
            NSString *hs = hAttr.stringValue;
            [root removeAttributeForName:@"height"];
            SetXMLAttr(root, @"width", hs);
        }
    }

    if (nextOrient == 1) {
        if (hadVB) SetXMLAttr(root, @"viewBox", origVB);
        else [root removeAttributeForName:@"viewBox"];
        if (wrapper) {
            NSUInteger idx = wrapper.index;
            NSArray<NSXMLNode *> *kids = [wrapper.children copy];
            for (NSXMLNode *kid in kids) {
                [kid detach];
                [root insertChild:kid atIndex:idx++];
            }
            [wrapper detach];
        }
    } else {
        NSString *newVB = nil;
        NSString *xform = nil;
        BOOL swapped = (nextOrient >= 5);
        newVB = swapped
            ? [NSString stringWithFormat:@"0 0 %@ %@", FormatSVGNum(h), FormatSVGNum(w)]
            : [NSString stringWithFormat:@"%@ %@ %@ %@", FormatSVGNum(x0), FormatSVGNum(y0), FormatSVGNum(w), FormatSVGNum(h)];
        switch (nextOrient) {
            case 2: xform = [NSString stringWithFormat:@"translate(%@ 0) scale(-1 1)", FormatSVGNum(2.0 * x0 + w)]; break;
            case 3: xform = [NSString stringWithFormat:@"translate(%@ %@) rotate(180)", FormatSVGNum(2.0 * x0 + w), FormatSVGNum(2.0 * y0 + h)]; break;
            case 4: xform = [NSString stringWithFormat:@"translate(0 %@) scale(1 -1)", FormatSVGNum(2.0 * y0 + h)]; break;
            case 5: xform = [NSString stringWithFormat:@"translate(%@ %@) matrix(0 1 1 0 0 0)", FormatSVGNum(-y0), FormatSVGNum(-x0)]; break;
            case 6: xform = [NSString stringWithFormat:@"translate(%@ %@) rotate(90)", FormatSVGNum(y0 + h), FormatSVGNum(-x0)]; break;
            case 7: xform = [NSString stringWithFormat:@"translate(%@ %@) matrix(0 -1 -1 0 0 0)", FormatSVGNum(y0 + h), FormatSVGNum(x0 + w)]; break;
            case 8: xform = [NSString stringWithFormat:@"translate(%@ %@) rotate(270)", FormatSVGNum(-y0), FormatSVGNum(x0 + w)]; break;
            default: break;
        }
        SetXMLAttr(root, @"viewBox", newVB);
        if (!wrapper) {
            wrapper = root.URI.length ? [NSXMLElement elementWithName:@"g" URI:root.URI]
                                      : [NSXMLElement elementWithName:@"g"];
            NSArray<NSXMLNode *> *children = [root.children copy];
            for (NSXMLNode *child in children) {
                if (child.kind != NSXMLElementKind) continue;
                if (IsSVGNonDrawableTag(((NSXMLElement *)child).localName)) continue;
                [child detach];
                [wrapper addChild:child];
            }
            NSString *savedVB = hadVB ? origVB : [@"none:" stringByAppendingString:origVB];
            SetXMLAttr(wrapper, @"data-redroom-viewbox", savedVB);
            [root addChild:wrapper];
        }
        [wrapper removeAttributeForName:@"data-loupe-rotate"];
        [wrapper removeAttributeForName:@"data-loupe-orient"];
        [wrapper removeAttributeForName:@"data-loupe-viewbox"];
        SetXMLAttr(wrapper, @"data-redroom-orient", [NSString stringWithFormat:@"%d", nextOrient]);
        SetXMLAttr(wrapper, @"transform", xform);
    }

    NSXMLNodeOptions xmlOpts = NSXMLNodePreserveWhitespace | NSXMLNodePreserveEntities |
                               NSXMLNodePreserveCDATA | NSXMLNodePreservePrefixes |
                               NSXMLNodeCompactEmptyElement | NSXMLNodeUseDoubleQuotes;
    NSData *outData = [doc XMLDataWithOptions:xmlOpts];
    if (!outData.length) return false;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *scratch = [fm URLForDirectory:NSItemReplacementDirectory inDomain:NSUserDomainMask
                       appropriateForURL:url create:YES error:nil];
    if (!scratch) return false;
    BOOL ok = NO;
    NSURL *temp = [scratch URLByAppendingPathComponent:url.lastPathComponent];
    if ([outData writeToURL:temp atomically:YES]) {
        NSImage *verify = [[NSImage alloc] initWithContentsOfURL:temp];
        if (verify.isValid) {
            ok = [fm replaceItemAtURL:url withItemAtURL:temp backupItemName:nil options:0 resultingItemURL:nil error:nil];
        }
    }
    [fm removeItemAtURL:scratch error:nil];
    return ok;
}

BOOL LPCanRotatePath(NSString *path) {
    if (!LPCanModifyDiskFile(path) || LPIsMediaPlaybackPath(path)) return NO;
    if (![NSFileManager.defaultManager isWritableFileAtPath:path]) return NO;
    NSURL *url = [NSURL fileURLWithPath:path];
    if (LPIsSVGPath(path)) return CanRotateSVG(url);
    static CFDictionaryRef opts;
    static NSSet<NSString *> *rotatableUTIs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        opts = CFBridgingRetain(@{(__bridge id)kCGImageSourceShouldCache: @NO});
        rotatableUTIs = [NSSet setWithArray:@[@"public.jpeg", @"public.png", @"public.heic", @"public.tiff"]];
    });
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, opts);
    if (!src) return NO;
    NSString *uti = (__bridge NSString *)CGImageSourceGetType(src);
    BOOL ok = uti && CGImageSourceGetCount(src) == 1 && [rotatableUTIs containsObject:uti];
    CFRelease(src);
    return ok;
}

BOOL LPCanCropPath(NSString *path) {
    if (!path.length || LPIsMediaPlaybackPath(path) || LPIsSVGPath(path)) return NO;
    return LPIsPhotoURI(path) ? YES : LPCanReadDiskFile(path);
}

BOOL LPCanStripPath(NSString *path) {
    if (!LPCanModifyDiskFile(path) || LPIsMediaPlaybackPath(path) || LPIsSVGPath(path)) return NO;
    if (![NSFileManager.defaultManager isWritableFileAtPath:path]) return NO;
    static CFDictionaryRef opts;
    static NSSet<NSString *> *writableUTIs;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        opts = CFBridgingRetain(@{(__bridge id)kCGImageSourceShouldCache: @NO});
        writableUTIs = [NSSet setWithArray:@[@"public.jpeg", @"public.png", @"public.heic", @"public.tiff", @"public.avif"]];
    });
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], opts);
    if (!src) return NO;
    NSString *uti = (__bridge NSString *)CGImageSourceGetType(src);
    BOOL ok = uti && CGImageSourceGetCount(src) == 1 && [writableUTIs containsObject:uti];
    CFRelease(src);
    return ok;
}

static bool TransformRasterOrientation(NSURL *url, int64_t (^nextTag)(int64_t cur)) {
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    if (!src) return false;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSURL *scratch = nil;
    BOOL ok = NO;
    if (CGImageSourceGetCount(src) != 1 || !CGImageSourceGetType(src)) goto cleanup;
    {
        NSDictionary *props = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(src, 0, NULL));
        int64_t tag = nextTag([props[(__bridge id)kCGImagePropertyOrientation] integerValue]);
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

// Write into a same-volume replacement directory. Verify the new tag before
// committing, since some destinations silently ignore orientation metadata.
bool redroom_rotate(TEXT(path), bool clockwise) {
    NSString *p = STRING(path);
    if (!LPCanModifyDiskFile(p) || ![NSFileManager.defaultManager isWritableFileAtPath:p]) return false;
    NSURL *url = [NSURL fileURLWithPath:p];
    if (LPIsSVGPath(p)) return TransformSVG(url, clockwise ? 1 : 0);
    return TransformRasterOrientation(url, ^int64_t(int64_t cur) { return redroom_orientation(cur, clockwise); });
}

bool redroom_flip(TEXT(path), bool horizontal) {
    NSString *p = STRING(path);
    if (!LPCanModifyDiskFile(p) || ![NSFileManager.defaultManager isWritableFileAtPath:p]) return false;
    NSURL *url = [NSURL fileURLWithPath:p];
    if (LPIsSVGPath(p)) return TransformSVG(url, horizontal ? 2 : 3);
    return TransformRasterOrientation(url, ^int64_t(int64_t cur) { return redroom_flip_orientation(cur, horizontal); });
}
