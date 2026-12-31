#import "Window.h"
#import <CoreServices/CoreServices.h>
#import <sys/attr.h>
#import <sys/vnode.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>

extern BOOL LPPhotoIsVideo(NSString *uri);

__attribute__((noinline)) NSString *LPS(const char *s) { return s ? [NSString stringWithUTF8String:s] : @""; }
__attribute__((noinline)) void LPToastC(const char *s) { LPToast(LPS(s)); }

__attribute__((noinline)) void LPToastOnHost(LPHost *target, NSString *text) {
    if (!text.length) return;
    LPHost *prev = host;
    if (target) host = target;
    LPToast(text);
    host = prev;
}

__attribute__((noinline)) void LPToastCOnHost(LPHost *target, const char *text) {
    LPToastOnHost(target, LPS(text));
}

__attribute__((noinline)) void LPToastOnHostMain(LPHost *target, NSString *text) {
    if (!text.length) return;
    dispatch_async(dispatch_get_main_queue(), ^{ LPToastOnHost(target, text); });
}

__attribute__((noinline)) void LPToastCOnHostMain(LPHost *target, const char *text) {
    LPToastOnHostMain(target, LPS(text));
}

__attribute__((noinline)) void LPToastAndChangeOnHostMain(LPHost *target, NSString *text, BOOL changed) {
    dispatch_async(dispatch_get_main_queue(), ^{
        LPToastOnHost(target, text);
        if (changed) [target dispatch:@"changed" value:@"" number:0];
    });
}

int64_t LPNextScanGen(LPHost *target, int64_t gen) {
    if (target) atomic_store_explicit(&target->_scanGen, gen, memory_order_release);
    return gen;
}

int64_t LPCurrentScanGen(LPHost *target) {
    return target ? atomic_load_explicit(&target->_scanGen, memory_order_acquire) : 0;
}

static __attribute__((noinline)) BOOL LPExtInList(const char *pathUtf8, const char *pipeList) {
    if (!pathUtf8) return NO;
    const char *dot = strrchr(pathUtf8, '.');
    if (!dot || dot[1] == '\0') return NO;
    const char *slash = strrchr(pathUtf8, '/');
    if (slash && dot < slash) return NO;
    char key[16];
    key[0] = '|';
    size_t n = 1;
    for (const char *p = dot + 1; *p; p++) {
        if (n >= sizeof(key) - 2) return NO;
        unsigned char c = (unsigned char)*p;
        if (c >= 'A' && c <= 'Z') c += 32;
        key[n++] = (char)c;
    }
    key[n++] = '|';
    key[n] = '\0';
    return strstr(pipeList, key) != NULL;
}

BOOL LPIsStreamURL(NSString *path) {
    const char *s = path.UTF8String;
    return s && (strncmp(s, "http://", 7) == 0 || strncmp(s, "https://", 8) == 0);
}

BOOL LPIsVideoPath(NSString *path) {
    if (!path.length) return NO;
    if (LPIsStreamURL(path)) return YES;
    if (LPIsPhotoURI(path)) return LPPhotoIsVideo(path);
    return LPExtInList(path.UTF8String, "|mov|mp4|m4v|mkv|webm|ts|m2ts|avi|flv|");
}

BOOL LPIsAudioPath(NSString *path) {
    if (!path.length || LPIsPhotoURI(path) || LPIsStreamURL(path)) return NO;
    return LPExtInList(path.UTF8String, "|mp3|m4a|flac|wav|aiff|aif|aac|ogg|opus|oga|caf|alac|");
}

BOOL LPIsMediaPlaybackPath(NSString *path) {
    return LPIsVideoPath(path) || LPIsAudioPath(path);
}

BOOL LPIsDemuxedPath(NSString *path) {
    if (!path.length || LPIsPhotoURI(path) || LPIsStreamURL(path)) return NO;
    return LPExtInList(path.UTF8String, "|mkv|webm|ts|m2ts|avi|flv|ogg|opus|oga|");
}

BOOL LPIsMKVPath(NSString *path) {
    return LPIsDemuxedPath(path);
}

BOOL LPIsSVGPath(NSString *path) {
    if (!path.length || LPIsPhotoURI(path)) return NO;
    if (LPExtInList(path.UTF8String, "|svg|")) return YES;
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

// Fast stack-based check for common media extensions avoids UTType/LaunchServices
// and NSString allocations during large folder scans; unknown/extensionless files still probe.
static BOOL IsMediaUTF8(const char *utf8Path, NSMutableDictionary<NSString *, NSNumber *> *extCache) {
    static const char *const kFastMedia =
        "|jpg|jpeg|png|heic|heif|webp|gif|tiff|tif|bmp|jxl|svg|avif|ico|psd|"
        "dng|cr2|cr3|nef|arw|raf|orf|rw2|pef|srw|raw|"
        "mov|mp4|m4v|mkv|webm|ts|m2ts|avi|flv|"
        "mp3|m4a|flac|wav|aiff|aif|aac|ogg|opus|oga|caf|alac|";
    if (LPExtInList(utf8Path, kFastMedia)) return YES;
    const char *dot = strrchr(utf8Path, '.');
    const char *slash = strrchr(utf8Path, '/');
    if (dot && dot[1] && (!slash || dot > slash)) {
        NSString *lower = [[NSString stringWithUTF8String:dot + 1] lowercaseString];
        NSNumber *cached = extCache[lower];
        if (cached) return cached.boolValue;
        UTType *extType = [UTType typeWithFilenameExtension:lower];
        if (extType && !extType.isDynamic) {
            BOOL ok = [extType conformsToType:UTTypeImage] || [extType conformsToType:UTTypeMovie] ||
                      [extType conformsToType:UTTypeAudio];
            extCache[lower] = @(ok);
            return ok;
        }
    }
    NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:utf8Path]];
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

static BOOL IsPackageDirName(const char *name) {
    static const char *const kPkgs =
        "|app|bundle|framework|photoslibrary|xcodeproj|xcworkspace|rtfd|"
        "pages|numbers|keynote|pkg|kext|plugin|workflow|fcpbundle|"
        "imovielibrary|tvlibrary|musiclibrary|playground|doccarchive|";
    return LPExtInList(name, kPkgs);
}

static void EmitScanEntry(const char *fullUtf8, const char *rootUtf8, size_t rootLen,
                          double cTime, double mTime,
                          NSMutableData *packedBuf, NSMutableArray<NSString *> *pathList, uint32_t *count) {
    const char *p = fullUtf8;
    if (rootLen && strncmp(p, "/private", 8) == 0 && strncmp(p + 8, rootUtf8, rootLen) == 0) p += 8;
    if (packedBuf) {
        struct __attribute__((packed)) { double c, m; uint32_t len; } hdr = { cTime, mTime, (uint32_t)strlen(p) };
        [packedBuf appendBytes:&hdr length:sizeof(hdr)];
        [packedBuf appendBytes:p length:hdr.len];
    }
    if (pathList) [pathList addObject:[NSString stringWithUTF8String:p]];
    (*count)++;
}

// High-throughput macOS getattrlistbulk() scanner: reads names, types, and timestamps
// in 64 KB kernel batches with zero NSURL/NSDate/NSNumber allocations per file.
static void ScanPathsNative(NSArray<NSString *> *paths, BOOL recursive, uint64_t limit,
                            BOOL (^isCurrent)(void), NSMutableData *packedBuf, NSMutableArray<NSString *> *pathList,
                            uint32_t *outCount) {
    NSMutableDictionary<NSString *, NSNumber *> *extCache = [NSMutableDictionary dictionaryWithCapacity:16];
    uint8_t *kbuf = malloc(65536);
    if (!kbuf) return;
    struct attrlist al = {0};
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_NAME | ATTR_CMN_OBJTYPE |
                    ATTR_CMN_CRTIME | ATTR_CMN_MODTIME;
    NSMutableArray<NSString *> *dirStack = [NSMutableArray arrayWithCapacity:64];
    char fullBuf[PATH_MAX];
    uint32_t count = 0;

    for (NSString *rawPath in paths) {
        if (count >= limit || (isCurrent && !isCurrent())) break;
        NSString *rootPath = rawPath.stringByStandardizingPath;
        const char *rootUtf8 = rootPath.UTF8String;
        if (!rootUtf8) continue;
        size_t rootLen = strlen(rootUtf8);
        struct stat st;
        if (stat(rootUtf8, &st) != 0) continue;
        if (!S_ISDIR(st.st_mode)) {
            if (S_ISREG(st.st_mode) && IsMediaUTF8(rootUtf8, extCache)) {
                double ct = (double)st.st_birthtimespec.tv_sec + (double)st.st_birthtimespec.tv_nsec * 1e-9;
                double mt = (double)st.st_mtimespec.tv_sec + (double)st.st_mtimespec.tv_nsec * 1e-9;
                EmitScanEntry(rootUtf8, rootUtf8, rootLen, ct, mt, packedBuf, pathList, &count);
            }
            continue;
        }
        [dirStack removeAllObjects];
        [dirStack addObject:rootPath];
        while (dirStack.count && count < limit) {
            if (isCurrent && !isCurrent()) break;
            NSString *dirStr = dirStack.lastObject;
            [dirStack removeLastObject];
            const char *dirUtf8 = dirStr.UTF8String;
            if (!dirUtf8) continue;
            size_t dlen = strlen(dirUtf8);
            while (dlen > 1 && dirUtf8[dlen - 1] == '/') dlen--;
            int fd = open(dirUtf8, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
            if (fd < 0) continue;
            BOOL fallback = NO;
            for (;;) {
                if (count >= limit || (isCurrent && !isCurrent())) break;
                int n = getattrlistbulk(fd, &al, kbuf, 65536, 0);
                if (n == 0) break;
                if (n < 0) {
                    if (errno == ENOTSUP || errno == EINVAL) fallback = YES;
                    break;
                }
                const uint8_t *entry = kbuf;
                for (int i = 0; i < n && count < limit; i++) {
                    uint32_t recLen = 0;
                    memcpy(&recLen, entry, 4);
                    if (recLen < 4 + sizeof(attribute_set_t)) break;
                    attribute_set_t ret;
                    memcpy(&ret, entry + 4, sizeof(ret));
                    const uint8_t *c = entry + 4 + sizeof(ret);
                    const char *name = NULL;
                    fsobj_type_t otype = VNON;
                    struct timespec cr = {0, 0}, mt = {0, 0};
                    if (ret.commonattr & ATTR_CMN_NAME) {
                        attrreference_t nr; memcpy(&nr, c, sizeof(nr));
                        name = (const char *)c + nr.attr_dataoffset;
                        c += sizeof(nr);
                    }
                    if (ret.commonattr & ATTR_CMN_OBJTYPE) {
                        memcpy(&otype, c, sizeof(otype)); c += sizeof(otype);
                    }
                    if (ret.commonattr & ATTR_CMN_CRTIME) {
                        memcpy(&cr, c, sizeof(cr)); c += sizeof(cr);
                    }
                    if (ret.commonattr & ATTR_CMN_MODTIME) {
                        memcpy(&mt, c, sizeof(mt)); c += sizeof(mt);
                    }
                    entry += recLen;
                    if (!name || name[0] == '.' || name[0] == '\0') continue;
                    size_t nlen = strlen(name);
                    if (dlen + 1 + nlen + 1 > sizeof(fullBuf)) continue;
                    memcpy(fullBuf, dirUtf8, dlen);
                    fullBuf[dlen] = '/';
                    memcpy(fullBuf + dlen + 1, name, nlen + 1);
                    if (otype == VLNK) {
                        struct stat lst;
                        if (stat(fullBuf, &lst) != 0) continue;
                        otype = S_ISDIR(lst.st_mode) ? VDIR : (S_ISREG(lst.st_mode) ? VREG : VNON);
                        cr = lst.st_birthtimespec;
                        mt = lst.st_mtimespec;
                    }
                    if (otype == VDIR) {
                        if (recursive && !IsPackageDirName(name)) {
                            [dirStack addObject:[NSString stringWithUTF8String:fullBuf]];
                        }
                    } else if (otype == VREG) {
                        if (IsMediaUTF8(fullBuf, extCache)) {
                            double cTime = (double)cr.tv_sec + (double)cr.tv_nsec * 1e-9;
                            double mTime = (double)mt.tv_sec + (double)mt.tv_nsec * 1e-9;
                            EmitScanEntry(fullBuf, rootUtf8, rootLen, cTime, mTime, packedBuf, pathList, &count);
                        }
                    }
                }
            }
            close(fd);
            if (fallback) {
                // Fallback for filesystems that do not implement getattrlistbulk (e.g. exotic FUSE/SMB).
                NSDirectoryEnumerationOptions opts = NSDirectoryEnumerationSkipsHiddenFiles |
                    NSDirectoryEnumerationSkipsPackageDescendants |
                    (recursive ? 0 : NSDirectoryEnumerationSkipsSubdirectoryDescendants);
                NSArray *keys = @[NSURLIsRegularFileKey, NSURLCreationDateKey, NSURLContentModificationDateKey];
                NSDirectoryEnumerator *en = [NSFileManager.defaultManager enumeratorAtURL:[NSURL fileURLWithPath:dirStr]
                    includingPropertiesForKeys:keys options:opts errorHandler:nil];
                for (NSURL *u in en) {
                    if (count >= limit || (isCurrent && !isCurrent())) break;
                    @autoreleasepool {
                        NSNumber *isReg = nil;
                        [u getResourceValue:&isReg forKey:NSURLIsRegularFileKey error:nil];
                        const char *uf = u.fileSystemRepresentation;
                        if (!isReg.boolValue || !uf || !IsMediaUTF8(uf, extCache)) continue;
                        NSDate *cd = nil, *md = nil;
                        [u getResourceValue:&cd forKey:NSURLCreationDateKey error:nil];
                        [u getResourceValue:&md forKey:NSURLContentModificationDateKey error:nil];
                        EmitScanEntry(uf, rootUtf8, rootLen, cd ? cd.timeIntervalSince1970 : 0.0,
                                      md ? md.timeIntervalSince1970 : 0.0, packedBuf, pathList, &count);
                    }
                }
            }
        }
    }
    free(kbuf);
    if (outCount) *outCount = count;
}

NSArray<NSString *> *LPExpandURLsToMediaPaths(NSArray<NSURL *> *urls, BOOL recursive, uint64_t limit) {
    NSMutableArray<NSString *> *inPaths = [NSMutableArray arrayWithCapacity:urls.count];
    for (NSURL *u in urls) if (u.isFileURL && u.path.length) [inPaths addObject:u.path];
    if (!inPaths.count) return @[];
    NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:inPaths.count];
    uint32_t count = 0;
    ScanPathsNative(inPaths, recursive, limit ?: 20000, nil, nil, out, &count);
    return out;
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
            NSMutableData *buf = [NSMutableData dataWithCapacity:8192];
            uint32_t count = 0;
            [buf appendBytes:&count length:sizeof(count)];
            ScanPathsNative(paths, recursive, limit, ^BOOL { return LPCurrentScanGen(target) == generation; }, buf, nil, &count);
            if (LPCurrentScanGen(target) != generation) return;
            memcpy(buf.mutableBytes, &count, sizeof(count));
            dispatch_async(dispatch_get_main_queue(), ^{ [target dispatchData:@"scanned" data:buf number:generation]; });
        }
    });
}

static BOOL WriteQuickActionWorkflow(NSString *servicesDir, NSString *name, NSString *menuTitle, NSString *action) {
    NSString *wfDir = [[servicesDir stringByAppendingPathComponent:[name stringByAppendingString:@".workflow"]]
                       stringByAppendingPathComponent:@"Contents"];
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm createDirectoryAtPath:wfDir withIntermediateDirectories:YES attributes:nil error:nil]) return NO;
    NSString *infoPlist = [NSString stringWithFormat:
        @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
        "<plist version=\"1.0\"><dict><key>NSServices</key><array><dict>"
        "<key>NSBackgroundColorName</key><string>background</string>"
        "<key>NSIconName</key><string>NSActionTemplate</string>"
        "<key>NSMenuItem</key><dict><key>default</key><string>%@</string></dict>"
        "<key>NSMessage</key><string>runWorkflowAsService</string>"
        "<key>NSRequiredContext</key><dict><key>NSApplicationIdentifier</key><string>com.apple.finder</string></dict>"
        "<key>NSSendFileTypes</key><array><string>public.item</string></array>"
        "</dict></array></dict></plist>\n", menuTitle];
    NSString *cmd = [NSString stringWithFormat:
        @"f=$(mktemp -t redroom-qa)\nprintf '%%s\\n' \"$@\" &gt; \"$f\"\nopen \"redroom://%@?list=$f\"", action];
    NSString *wflow = [NSString stringWithFormat:
        @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        "<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
        "<plist version=\"1.0\"><dict>"
        "<key>AMApplicationBuild</key><string>534</string>"
        "<key>AMApplicationVersion</key><string>2.10</string>"
        "<key>AMDocumentVersion</key><string>2</string>"
        "<key>actions</key><array><dict><key>action</key><dict>"
        "<key>AMAccepts</key><dict><key>Container</key><string>List</string><key>Optional</key><true/>"
        "<key>Types</key><array><string>com.apple.cocoa.path</string></array></dict>"
        "<key>AMActionVersion</key><string>2.0.3</string>"
        "<key>AMApplication</key><array><string>Automator</string></array>"
        "<key>AMProvides</key><dict><key>Container</key><string>List</string>"
        "<key>Types</key><array><string>com.apple.cocoa.path</string></array></dict>"
        "<key>ActionBundlePath</key><string>/System/Library/Automator/Run Shell Script.action</string>"
        "<key>ActionName</key><string>Run Shell Script</string>"
        "<key>ActionParameters</key><dict>"
        "<key>COMMAND_STRING</key><string>%@</string>"
        "<key>CheckedForUserDefaultShell</key><true/>"
        "<key>inputMethod</key><integer>1</integer>"
        "<key>shell</key><string>/bin/zsh</string>"
        "<key>source</key><string></string></dict>"
        "<key>BundleIdentifier</key><string>com.apple.RunShellScript</string>"
        "<key>CFBundleVersion</key><string>2.0.3</string>"
        "<key>CanShowSelectedItemsWhenRun</key><false/>"
        "<key>CanShowWhenRun</key><true/>"
        "<key>Class Name</key><string>RunShellScriptAction</string>"
        "<key>InputUUID</key><string>1A2B3C4D-1111-4000-8000-000000000001</string>"
        "<key>OutputUUID</key><string>1A2B3C4D-1111-4000-8000-000000000002</string>"
        "<key>UUID</key><string>1A2B3C4D-1111-4000-8000-000000000003</string>"
        "</dict></dict></array>"
        "<key>connectors</key><dict/>"
        "<key>workflowMetaData</key><dict>"
        "<key>applicationBundleID</key><string>com.apple.finder</string>"
        "<key>applicationBundleIDsByPath</key><dict><key>/System/Library/CoreServices/Finder.app</key><string>com.apple.finder</string></dict>"
        "<key>applicationPath</key><string>/System/Library/CoreServices/Finder.app</string>"
        "<key>inputTypeIdentifier</key><string>com.apple.Automator.fileSystemObject</string>"
        "<key>outputTypeIdentifier</key><string>com.apple.Automator.nothing</string>"
        "<key>presentationMode</key><integer>15</integer>"
        "<key>processesInput</key><integer>0</integer>"
        "<key>serviceApplicationBundleID</key><string>com.apple.finder</string>"
        "<key>serviceApplicationPath</key><string>/System/Library/CoreServices/Finder.app</string>"
        "<key>serviceInputTypeIdentifier</key><string>com.apple.Automator.fileSystemObject</string>"
        "<key>serviceOutputTypeIdentifier</key><string>com.apple.Automator.nothing</string>"
        "<key>serviceProcessesInput</key><integer>0</integer>"
        "<key>systemImageName</key><string>NSActionTemplate</string>"
        "<key>useAutomaticInputType</key><integer>0</integer>"
        "<key>workflowTypeIdentifier</key><string>com.apple.Automator.servicesMenu</string>"
        "</dict></dict></plist>\n", cmd];
    BOOL ok1 = [infoPlist writeToFile:[wfDir stringByAppendingPathComponent:@"Info.plist"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    BOOL ok2 = [wflow writeToFile:[wfDir stringByAppendingPathComponent:@"document.wflow"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
    return ok1 && ok2;
}

void LPInstallFinderQuickActions(LPHost *target) {
    NSString *servicesDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Services"];
    BOOL ok1 = WriteQuickActionWorkflow(servicesDir, @"Compress with Redroom", @"Compress to Size with Redroom", @"compress");
    BOOL ok2 = WriteQuickActionWorkflow(servicesDir, @"Convert File Type with Redroom", @"Convert File Type with Redroom", @"convert");
    if (ok1 && ok2) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSTask *t = [NSTask new];
            t.executableURL = [NSURL fileURLWithPath:@"/System/Library/CoreServices/pbs"];
            t.arguments = @[@"-flush"];
            [t launchAndReturnError:nil];
            [t waitUntilExit];
        });
        LPToastCOnHostMain(target, "Installed Finder Quick Actions (Compress & Convert)");
    } else {
        LPToastCOnHostMain(target, "Couldn’t install Finder Quick Actions");
    }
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
