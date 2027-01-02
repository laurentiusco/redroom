#import "Window.h"
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <sys/xattr.h>

static NSString *const kDefaultAppcastURL = @"https://github.com/laurentiusco/redroom/releases/latest/download/appcast.xml";
static NSString *const kSigningRequirement =
    @"anchor apple generic and identifier \"app.redroom.viewer\" and certificate leaf[subject.OU] = \"9B8XUX8SUV\"";

#pragma mark - Sparkle Appcast RSS Parser

LP_DIRECT_MEMBERS
@interface LPAppcastItem : NSObject
@property (nonatomic) NSString *version;       // sparkle:shortVersionString (e.g. "1.15.0")
@property (nonatomic) NSString *build;         // sparkle:version (e.g. "21")
@property (nonatomic) NSString *minOS;         // sparkle:minimumSystemVersion (e.g. "15.0")
@property (nonatomic) NSString *downloadURL;   // enclosure url
@property (nonatomic) NSString *sha256;        // sparkle:sha256
@property (nonatomic) uint64_t length;         // enclosure length in bytes
@property (nonatomic) NSString *notes;         // description text
@end
@implementation LPAppcastItem
@end

LP_DIRECT_MEMBERS
@interface LPAppcastParser : NSObject <NSXMLParserDelegate>
@property (nonatomic) NSMutableArray<LPAppcastItem *> *items;
@end

@implementation LPAppcastParser {
    LPAppcastItem *_cur;
    NSMutableString *_buf;
}

- (instancetype)init {
    if ((self = [super init])) {
        _items = [NSMutableArray array];
    }
    return self;
}

static NSString *StripHTMLToNotes(NSString *raw) {
    if (!raw.length) return @"";
    NSString *s = raw;
    s = [s stringByReplacingOccurrencesOfString:LPS("</li>") withString:LPS("\n")];
    s = [s stringByReplacingOccurrencesOfString:LPS("<br/>") withString:LPS("\n")];
    s = [s stringByReplacingOccurrencesOfString:LPS("<br />") withString:LPS("\n")];
    s = [s stringByReplacingOccurrencesOfString:LPS("<br>") withString:LPS("\n")];
    s = [s stringByReplacingOccurrencesOfString:LPS("</p>") withString:LPS("\n\n")];
    s = [s stringByReplacingOccurrencesOfString:LPS("<li>") withString:LPS("• ")];
    NSMutableString *out = [NSMutableString stringWithCapacity:s.length];
    BOOL inTag = NO;
    for (NSUInteger i = 0; i < s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if (c == '<') { inTag = YES; continue; }
        if (c == '>') { inTag = NO; continue; }
        if (!inTag) [out appendFormat:@"%C", c];
    }
    NSString *res = [out stringByReplacingOccurrencesOfString:LPS("&amp;") withString:LPS("&")];
    res = [res stringByReplacingOccurrencesOfString:LPS("&lt;") withString:LPS("<")];
    res = [res stringByReplacingOccurrencesOfString:LPS("&gt;") withString:LPS(">")];
    res = [res stringByReplacingOccurrencesOfString:LPS("&quot;") withString:LPS("\"")];
    res = [res stringByReplacingOccurrencesOfString:LPS("&#39;") withString:LPS("'")];
    return [res stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

- (void)parser:(NSXMLParser *)parser didStartElement:(NSString *)el namespaceURI:(NSString *)ns
 qualifiedName:(NSString *)qName attributes:(NSDictionary<NSString *, NSString *> *)attrs {
    NSString *name = qName.length ? qName : el;
    if ([name isEqualToString:LPS("item")]) {
        _cur = [LPAppcastItem new];
        return;
    }
    if (!_cur) return;
    if ([name isEqualToString:LPS("enclosure")]) {
        NSString *u = attrs[LPS("url")];
        if (u.length) _cur.downloadURL = u;
        NSString *len = attrs[LPS("length")];
        if (len.length) _cur.length = (uint64_t)strtoull(len.UTF8String, NULL, 10);
        NSString *sv = attrs[LPS("sparkle:version")];
        if (sv.length) _cur.build = sv;
        NSString *ss = attrs[LPS("sparkle:shortVersionString")];
        if (ss.length) _cur.version = ss;
        NSString *sh = attrs[LPS("sparkle:sha256")];
        if (sh.length) _cur.sha256 = sh;
    } else if ([name isEqualToString:LPS("sparkle:version")] ||
               [name isEqualToString:LPS("sparkle:shortVersionString")] ||
               [name isEqualToString:LPS("sparkle:minimumSystemVersion")] ||
               [name isEqualToString:LPS("description")] ||
               [name isEqualToString:LPS("title")]) {
        _buf = [NSMutableString string];
    }
}

- (void)parser:(NSXMLParser *)parser foundCharacters:(NSString *)string {
    if (_buf) [_buf appendString:string];
}

- (void)parser:(NSXMLParser *)parser foundCDATA:(NSData *)CDATABlock {
    if (_buf && CDATABlock.length) {
        NSString *s = [[NSString alloc] initWithData:CDATABlock encoding:NSUTF8StringEncoding];
        if (s) [_buf appendString:s];
    }
}

- (void)parser:(NSXMLParser *)parser didEndElement:(NSString *)el namespaceURI:(NSString *)ns
 qualifiedName:(NSString *)qName {
    NSString *name = qName.length ? qName : el;
    if ([name isEqualToString:LPS("item")]) {
        if (_cur.downloadURL.length) [_items addObject:_cur];
        _cur = nil;
        _buf = nil;
        return;
    }
    if (!_cur || !_buf) return;
    NSString *val = [_buf stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if ([name isEqualToString:LPS("sparkle:version")] && val.length) _cur.build = val;
    else if ([name isEqualToString:LPS("sparkle:shortVersionString")] && val.length) _cur.version = val;
    else if ([name isEqualToString:LPS("sparkle:minimumSystemVersion")] && val.length) _cur.minOS = val;
    else if ([name isEqualToString:LPS("description")] && val.length) _cur.notes = StripHTMLToNotes(val);
    else if ([name isEqualToString:LPS("title")] && !_cur.version.length && val.length) _cur.version = val;
    _buf = nil;
}
@end

static NSComparisonResult CompareDotVersions(NSString *a, NSString *b) {
    NSArray<NSString *> *pa = [a componentsSeparatedByString:LPS(".")];
    NSArray<NSString *> *pb = [b componentsSeparatedByString:LPS(".")];
    NSUInteger n = MAX(pa.count, pb.count);
    for (NSUInteger i = 0; i < n; i++) {
        NSInteger va = (i < pa.count) ? pa[i].integerValue : 0;
        NSInteger vb = (i < pb.count) ? pb[i].integerValue : 0;
        if (va < vb) return NSOrderedAscending;
        if (va > vb) return NSOrderedDescending;
    }
    return NSOrderedSame;
}

static BOOL MeetsMinOS(NSString *minOS) {
    if (!minOS.length) return YES;
    NSOperatingSystemVersion v = NSProcessInfo.processInfo.operatingSystemVersion;
    NSString *cur = [NSString stringWithFormat:@"%ld.%ld.%ld",
                     (long)v.majorVersion, (long)v.minorVersion, (long)v.patchVersion];
    return CompareDotVersions(cur, minOS) != NSOrderedAscending;
}

static BOOL IsItemNewer(LPAppcastItem *item, NSString *curVersion, NSString *curBuild) {
    if (!item || !MeetsMinOS(item.minOS)) return NO;
    if (item.version.length && curVersion.length) {
        NSComparisonResult cmp = CompareDotVersions(item.version, curVersion);
        if (cmp == NSOrderedDescending) return YES;
        if (cmp == NSOrderedAscending) return NO;
    }
    if (item.build.length && curBuild.length) {
        return item.build.integerValue > curBuild.integerValue;
    }
    return NO;
}

BOOL LPParseAppcastData(NSData *xmlData, NSString **outVersion, NSString **outBuild, NSString **outMinOS,
                        NSString **outURL, NSString **outSha256, uint64_t *outLength, NSString **outNotes) {
    if (!xmlData.length) return NO;
    LPAppcastParser *delegate = [LPAppcastParser new];
    NSXMLParser *parser = [[NSXMLParser alloc] initWithData:xmlData];
    parser.delegate = delegate;
    if (![parser parse] || !delegate.items.count) return NO;
    LPAppcastItem *best = nil;
    for (LPAppcastItem *it in delegate.items) {
        if (!MeetsMinOS(it.minOS)) continue;
        if (!best || IsItemNewer(it, best.version, best.build)) best = it;
    }
    if (!best) return NO;
    if (outVersion) *outVersion = best.version ?: @"";
    if (outBuild)   *outBuild   = best.build ?: @"";
    if (outMinOS)   *outMinOS   = best.minOS ?: @"";
    if (outURL)     *outURL     = best.downloadURL ?: @"";
    if (outSha256)  *outSha256  = best.sha256 ?: @"";
    if (outLength)  *outLength  = best.length;
    if (outNotes)   *outNotes   = best.notes ?: @"";
    return YES;
}

#pragma mark - Cryptographic Verification & Atomic In-Place Install

static NSString *SHA256HexOfFile(NSURL *fileURL) {
    NSInputStream *stream = [NSInputStream inputStreamWithURL:fileURL];
    if (!stream) return nil;
    [stream open];
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    uint8_t buf[65536];
    for (;;) {
        NSInteger n = [stream read:buf maxLength:sizeof(buf)];
        if (n > 0) CC_SHA256_Update(&ctx, buf, (CC_LONG)n);
        else break;
    }
    [stream close];
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    char hex[CC_SHA256_DIGEST_LENGTH * 2 + 1];
    static const char kHex[] = "0123456789abcdef";
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        hex[i * 2]     = kHex[digest[i] >> 4];
        hex[i * 2 + 1] = kHex[digest[i] & 0x0F];
    }
    hex[CC_SHA256_DIGEST_LENGTH * 2] = '\0';
    return LPS(hex);
}

static BOOL VerifySignedRedroomBundle(NSURL *appURL, NSString **outErr) {
    SecStaticCodeRef code = NULL;
    OSStatus st = SecStaticCodeCreateWithPath((__bridge CFURLRef)appURL, kSecCSDefaultFlags, &code);
    if (st != errSecSuccess || !code) {
        if (outErr) *outErr = LPS("Couldn’t read update bundle signature");
        return NO;
    }
    SecRequirementRef req = NULL;
    st = SecRequirementCreateWithString((__bridge CFStringRef)kSigningRequirement, kSecCSDefaultFlags, &req);
    if (st != errSecSuccess || !req) {
        CFRelease(code);
        if (outErr) *outErr = LPS("Internal signing requirement error");
        return NO;
    }
    CFErrorRef cfErr = NULL;
    st = SecStaticCodeCheckValidityWithErrors(code, kSecCSCheckAllArchitectures | kSecCSCheckNestedCode, req, &cfErr);
    CFRelease(req);
    CFRelease(code);
    if (st != errSecSuccess) {
        if (outErr) {
            NSError *e = cfErr ? (__bridge_transfer NSError *)cfErr : nil;
            *outErr = e.localizedDescription ?: LPS("Update signature verification failed");
        } else if (cfErr) {
            CFRelease(cfErr);
        }
        return NO;
    }
    if (cfErr) CFRelease(cfErr);
    return YES;
}

static BOOL LPUpdaterRunTool(NSString *launchPath, NSArray<NSString *> *args) {
    NSTask *task = [NSTask new];
    task.executableURL = [NSURL fileURLWithPath:launchPath];
    task.arguments = args;
    task.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    task.standardError = [NSFileHandle fileHandleWithNullDevice];
    NSError *err = nil;
    if (![task launchAndReturnError:&err]) return NO;
    [task waitUntilExit];
    return task.terminationStatus == 0;
}

static BOOL IsAppBundleWritableForSwap(NSURL *bundleURL) {
    NSString *path = bundleURL.path;
    if (![path hasSuffix:LPS(".app")]) return NO;
    if ([path containsString:LPS("/AppTranslocation/")] || [path hasPrefix:LPS("/Volumes/")]) return NO;
    NSString *parent = path.stringByDeletingLastPathComponent;
    return [NSFileManager.defaultManager isWritableFileAtPath:parent] &&
           [NSFileManager.defaultManager isWritableFileAtPath:path];
}

static void LaunchPostExitRelauncher(NSString *appPath) {
    NSTask *helper = [NSTask new];
    helper.executableURL = [NSURL fileURLWithPath:LPS("/bin/sh")];
    NSString *script = LPS("pid=\"$1\"; app=\"$2\"; "
                           "i=0; while kill -0 \"$pid\" 2>/dev/null && [ $i -lt 100 ]; do sleep 0.1; i=$((i+1)); done; "
                           "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f \"$app\" >/dev/null 2>&1; "
                           "open -n \"$app\"");
    helper.arguments = @[LPS("-c"), script, LPS("_"),
                         [NSString stringWithFormat:@"%d", getpid()], appPath];
    helper.standardOutput = [NSFileHandle fileHandleWithNullDevice];
    helper.standardError = [NSFileHandle fileHandleWithNullDevice];
    [helper launchAndReturnError:nil];
}

#pragma mark - Native Update Sheet & Background Checker

LP_DIRECT_MEMBERS
@interface LPUpdaterController : NSObject <NSURLSessionDownloadDelegate>
@property (nonatomic, weak) LPHost *host;
@property (nonatomic) LPAppcastItem *item;
@property (nonatomic) NSWindow *panel;
@property (nonatomic) NSTextField *statusLabel;
@property (nonatomic) NSProgressIndicator *progressBar;
@property (nonatomic) NSButton *installBtn;
@property (nonatomic) NSButton *laterBtn;
@property (nonatomic) NSButton *skipBtn;
@property (nonatomic) NSURLSession *session;
@property (nonatomic) NSURLSessionDownloadTask *downloadTask;
@property (nonatomic) BOOL busy;
- (void)presentUpdate:(LPAppcastItem *)item onHost:(LPHost *)target;
@end

static LPUpdaterController *activeUpdater;
static BOOL updateCheckInFlight;

@implementation LPUpdaterController

- (void)presentUpdate:(LPAppcastItem *)item onHost:(LPHost *)target {
    _host = target;
    _item = item;

    NSString *curVer = NSBundle.mainBundle.infoDictionary[LPS("CFBundleShortVersionString")] ?: LPS("1.0.0");
    NSWindow *w = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 456, 308)
                                              styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                                backing:NSBackingStoreBuffered defer:NO];
    w.title = LPS("Software Update");
    w.releasedWhenClosed = NO;
    _panel = w;
    NSView *cv = w.contentView;

    NSImageView *icon = [[NSImageView alloc] initWithFrame:NSMakeRect(20, 228, 60, 60)];
    icon.image = NSApp.applicationIconImage;
    [cv addSubview:icon];

    NSTextField *title = [NSTextField labelWithString:LPS("A new version of Redroom is available")];
    title.font = [NSFont systemFontOfSize:14.5 weight:NSFontWeightSemibold];
    title.frame = NSMakeRect(94, 266, 342, 20);
    [cv addSubview:title];

    NSString *szStr = item.length > 0
        ? [NSString stringWithFormat:@" · %.0f KB", (double)item.length / 1024.0]
        : @"";
    if (item.length >= 1024 * 1024) szStr = [NSString stringWithFormat:@" · %.1f MB", (double)item.length / (1024.0 * 1024.0)];
    NSTextField *sub = [NSTextField labelWithString:[NSString stringWithFormat:@"Redroom %@ is ready to install (you have %@)%@",
                                                     item.version.length ? item.version : item.build, curVer, szStr]];
    sub.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    sub.textColor = NSColor.secondaryLabelColor;
    sub.frame = NSMakeRect(94, 244, 342, 18);
    [cv addSubview:sub];

    NSTextField *notesHdr = [NSTextField labelWithString:LPS("Release Notes:")];
    notesHdr.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    notesHdr.frame = NSMakeRect(20, 200, 140, 16);
    [cv addSubview:notesHdr];

    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(20, 82, 416, 112)];
    sv.hasVerticalScroller = YES;
    sv.borderType = NSBezelBorder;
    NSTextView *tv = [[NSTextView alloc] initWithFrame:sv.bounds];
    tv.editable = NO;
    tv.selectable = YES;
    tv.font = [NSFont systemFontOfSize:12 weight:NSFontWeightRegular];
    tv.textContainerInset = NSMakeSize(6, 6);
    tv.string = item.notes.length ? item.notes : LPS("Bug fixes and performance improvements.");
    tv.autoresizingMask = NSViewWidthSizable;
    sv.documentView = tv;
    [cv addSubview:sv];

    _statusLabel = [NSTextField labelWithString:LPS("Verified with Apple Developer ID signature & SHA-256")];
    _statusLabel.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightRegular];
    _statusLabel.textColor = NSColor.secondaryLabelColor;
    _statusLabel.frame = NSMakeRect(20, 56, 416, 16);
    [cv addSubview:_statusLabel];

    _progressBar = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(20, 46, 416, 8)];
    _progressBar.style = NSProgressIndicatorStyleBar;
    _progressBar.indeterminate = NO;
    _progressBar.minValue = 0;
    _progressBar.maxValue = 1;
    _progressBar.hidden = YES;
    [cv addSubview:_progressBar];

    _skipBtn = [NSButton buttonWithTitle:LPS("Skip This Version") target:self action:@selector(hitSkip:)];
    _skipBtn.frame = NSMakeRect(16, 12, 134, 28);
    [cv addSubview:_skipBtn];

    _laterBtn = [NSButton buttonWithTitle:LPS("Later") target:self action:@selector(hitLater:)];
    _laterBtn.keyEquivalent = LPS("\033");
    _laterBtn.frame = NSMakeRect(246, 12, 74, 28);
    [cv addSubview:_laterBtn];

    _installBtn = [NSButton buttonWithTitle:LPS("Install Update") target:self action:@selector(hitInstall:)];
    _installBtn.keyEquivalent = LPS("\r");
    _installBtn.bezelColor = NSColor.controlAccentColor;
    _installBtn.frame = NSMakeRect(326, 12, 114, 28);
    [cv addSubview:_installBtn];

    if (target.window && !target.window.attachedSheet) {
        [target.window beginSheet:w completionHandler:^(NSModalResponse resp) {
            [self cleanupSession];
            activeUpdater = nil;
        }];
    } else {
        [w center];
        [w makeKeyAndOrderFront:nil];
    }
}

- (void)cleanupSession {
    [_downloadTask cancel];
    _downloadTask = nil;
    [_session invalidateAndCancel];
    _session = nil;
    LPSetDockProgress(-1.0);
}

- (void)closeSheet {
    [self cleanupSession];
    if (_host.window.attachedSheet == _panel) [_host.window endSheet:_panel];
    else { [_panel close]; activeUpdater = nil; }
}

- (void)hitLater:(id)sender { [self closeSheet]; }

- (void)hitSkip:(id)sender {
    NSString *key = _item.version.length ? _item.version : _item.build;
    if (key.length) [NSUserDefaults.standardUserDefaults setObject:key forKey:LPS("skippedUpdateVersion")];
    [self closeSheet];
}

- (void)failWithMessage:(NSString *)msg {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_busy = NO;
        LPSetDockProgress(-1.0);
        self->_progressBar.hidden = YES;
        self->_installBtn.enabled = YES;
        self->_skipBtn.enabled = YES;
        self->_laterBtn.title = LPS("Close");
        self->_statusLabel.textColor = NSColor.systemRedColor;
        self->_statusLabel.stringValue = msg ?: LPS("Update failed");
    });
}

- (void)hitInstall:(id)sender {
    if (_busy) return;
    NSURL *url = [NSURL URLWithString:_item.downloadURL];
    if (!url || ![url.scheme.lowercaseString isEqualToString:LPS("https")]) {
        [self failWithMessage:LPS("Refused insecure non-HTTPS download URL")];
        return;
    }
    _busy = YES;
    _installBtn.enabled = NO;
    _skipBtn.enabled = NO;
    _laterBtn.title = LPS("Cancel");
    _progressBar.hidden = NO;
    _progressBar.doubleValue = 0.0;
    _statusLabel.textColor = NSColor.secondaryLabelColor;
    _statusLabel.stringValue = LPS("Downloading update…");
    LPSetDockProgress(0.05);

    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.timeoutIntervalForRequest = 30.0;
    cfg.timeoutIntervalForResource = 180.0;
    _session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:NSOperationQueue.mainQueue];
    _downloadTask = [_session downloadTaskWithURL:url];
    [_downloadTask resume];
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task
      didWriteData:(int64_t)bytesWritten totalBytesWritten:(int64_t)totalWritten
totalBytesExpectedToWrite:(int64_t)totalExpected {
    int64_t denom = totalExpected > 0 ? totalExpected : (int64_t)_item.length;
    if (denom > 0) {
        double frac = MAX(0.0, MIN(1.0, (double)totalWritten / (double)denom));
        _progressBar.doubleValue = frac;
        LPSetDockProgress(frac * 0.85);
        _statusLabel.stringValue = [NSString stringWithFormat:@"Downloading… %d%% (%.0f / %.0f KB)",
                                    (int)llround(frac * 100.0), (double)totalWritten / 1024.0, (double)denom / 1024.0];
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (error && error.code != NSURLErrorCancelled) {
        [self failWithMessage:[LPS("Download failed: ") stringByAppendingString:error.localizedDescription]];
    }
}

- (void)URLSession:(NSURLSession *)session downloadTask:(NSURLSessionDownloadTask *)task
didFinishDownloadingToURL:(NSURL *)location {
    if (!location) { [self failWithMessage:LPS("Missing downloaded archive")]; return; }
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *stagePath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                           [LPS("redroom-update-") stringByAppendingString:NSUUID.UUID.UUIDString]];
    NSURL *stageURL = [NSURL fileURLWithPath:stagePath];
    NSURL *zipURL = [stageURL URLByAppendingPathComponent:LPS("update.zip")];
    if (![fm createDirectoryAtURL:stageURL withIntermediateDirectories:YES attributes:nil error:nil] ||
        ![fm copyItemAtURL:location toURL:zipURL error:nil]) {
        [self failWithMessage:LPS("Couldn’t stage update archive")];
        return;
    }

    NSString *expectedSha = _item.sha256;
    NSString *ver = _item.version.length ? _item.version : _item.build;
    _progressBar.doubleValue = 0.90;
    LPSetDockProgress(0.92);
    _statusLabel.stringValue = LPS("Verifying SHA-256 & Apple Developer ID signature…");

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        // 1. Verify SHA-256 digest if declared in appcast
        if (expectedSha.length) {
            NSString *actualSha = SHA256HexOfFile(zipURL);
            if (!actualSha.length || [actualSha caseInsensitiveCompare:expectedSha] != NSOrderedSame) {
                [fm removeItemAtURL:stageURL error:nil];
                [self failWithMessage:LPS("SHA-256 checksum mismatch — update rejected")];
                return;
            }
        }
        // 2. Extract archive with ditto (preserves macOS symlinks & code signing resources)
        NSURL *extractURL = [stageURL URLByAppendingPathComponent:LPS("extract")];
        [fm createDirectoryAtURL:extractURL withIntermediateDirectories:YES attributes:nil error:nil];
        if (!LPUpdaterRunTool(LPS("/usr/bin/ditto"), @[LPS("-x"), LPS("-k"), zipURL.path, extractURL.path])) {
            [fm removeItemAtURL:stageURL error:nil];
            [self failWithMessage:LPS("Couldn’t unpack update archive")];
            return;
        }
        NSURL *stagedApp = [extractURL URLByAppendingPathComponent:LPS("Redroom.app")];
        if (![fm fileExistsAtPath:stagedApp.path]) {
            [fm removeItemAtURL:stageURL error:nil];
            [self failWithMessage:LPS("Redroom.app not found in archive")];
            return;
        }
        // 3. Verify Apple Developer ID signature, bundle ID, and Team ID (9B8XUX8SUV)
        NSString *sigErr = nil;
        if (!VerifySignedRedroomBundle(stagedApp, &sigErr)) {
            [fm removeItemAtURL:stageURL error:nil];
            [self failWithMessage:sigErr];
            return;
        }
        // 4. Clear quarantine xattr on verified app
        LPUpdaterRunTool(LPS("/usr/bin/xattr"), @[LPS("-dr"), LPS("com.apple.quarantine"), stagedApp.path]);

        NSURL *curApp = NSBundle.mainBundle.bundleURL;
        if (IsAppBundleWritableForSwap(curApp)) {
            NSError *swapErr = nil;
            BOOL replaced = [fm replaceItemAtURL:curApp withItemAtURL:stagedApp backupItemName:nil
                                         options:NSFileManagerItemReplacementUsingNewMetadataOnly
                                resultingItemURL:NULL error:&swapErr];
            [fm removeItemAtURL:stageURL error:nil];
            if (!replaced) {
                [self failWithMessage:swapErr.localizedDescription ?: LPS("Couldn’t replace Redroom.app")];
                return;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                LPSetDockProgress(-1.0);
                self->_statusLabel.stringValue = [NSString stringWithFormat:@"Restarting Redroom %@…", ver];
                LaunchPostExitRelauncher(curApp.path);
                [NSApp terminate:nil];
            });
        } else {
            // Read-only or non-.app location: reveal verified Redroom.app in Finder for manual drag
            dispatch_async(dispatch_get_main_queue(), ^{
                [self closeSheet];
                [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[stagedApp]];
                LPToastCOnHost(self->_host, "Verified update ready — drag Redroom.app to Applications");
            });
        }
    });
}
@end

BOOL LPAutoCheckUpdatesEnabled(void) {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([ud objectForKey:LPS("autoCheckUpdates")] == nil) return YES;
    return [ud boolForKey:LPS("autoCheckUpdates")];
}

void LPToggleAutoCheckUpdates(LPHost *target) {
    BOOL next = !LPAutoCheckUpdatesEnabled();
    [NSUserDefaults.standardUserDefaults setBool:next forKey:LPS("autoCheckUpdates")];
    appDelegate.commands[LPS("autoCheckUpdates")].state = next ? NSControlStateValueOn : NSControlStateValueOff;
    LPToastCOnHost(target, next ? "Automatic update checks on" : "Automatic update checks off");
}

void LPCheckForUpdates(LPHost *target, BOOL userInitiated) {
    if (updateCheckInFlight || activeUpdater) {
        if (userInitiated && activeUpdater.panel) [activeUpdater.panel makeKeyAndOrderFront:nil];
        return;
    }
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if (!userInitiated) {
        if (!LPAutoCheckUpdatesEnabled()) return;
        // Skip silent checks when running unsigned/non-.app smoke or dev builds
        if (![NSBundle.mainBundle.bundleURL.path hasSuffix:LPS(".app")]) return;
        double last = [ud doubleForKey:LPS("lastUpdateCheckAt")];
        if (last > 0 && (CFAbsoluteTimeGetCurrent() - last) < 86400.0) return;
    }
    NSString *feedStr = NSBundle.mainBundle.infoDictionary[LPS("SUFeedURL")] ?: kDefaultAppcastURL;
    NSURL *feedURL = [NSURL URLWithString:feedStr];
    if (!feedURL || ![feedURL.scheme.lowercaseString isEqualToString:LPS("https")]) return;

    updateCheckInFlight = YES;
    if (userInitiated) LPToastCOnHost(target, "Checking for updates…");

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:feedURL];
    req.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    req.timeoutInterval = 12.0;
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            updateCheckInFlight = NO;
            if (err || !data.length) {
                if (userInitiated) {
                    LPToastOnHost(target, err
                        ? [LPS("Update check failed: ") stringByAppendingString:err.localizedDescription]
                        : LPS("Couldn’t reach update server"));
                }
                return;
            }
            [ud setDouble:CFAbsoluteTimeGetCurrent() forKey:LPS("lastUpdateCheckAt")];
            NSString *ver = nil, *bld = nil, *minOS = nil, *dlURL = nil, *sha = nil, *notes = nil;
            uint64_t len = 0;
            if (!LPParseAppcastData(data, &ver, &bld, &minOS, &dlURL, &sha, &len, &notes)) {
                if (userInitiated) LPToastCOnHost(target, "Couldn’t parse update feed");
                return;
            }
            LPAppcastItem *item = [LPAppcastItem new];
            item.version = ver; item.build = bld; item.minOS = minOS;
            item.downloadURL = dlURL; item.sha256 = sha; item.length = len; item.notes = notes;

            NSString *curVer = NSBundle.mainBundle.infoDictionary[LPS("CFBundleShortVersionString")] ?: LPS("0.0.0");
            NSString *curBld = NSBundle.mainBundle.infoDictionary[LPS("CFBundleVersion")] ?: LPS("0");
            if (!IsItemNewer(item, curVer, curBld)) {
                if (userInitiated) {
                    LPToastOnHost(target, [NSString stringWithFormat:@"Redroom %@ is up to date", curVer]);
                }
                return;
            }
            if (!userInitiated) {
                NSString *skipped = [ud stringForKey:LPS("skippedUpdateVersion")];
                if (skipped.length && ([skipped isEqualToString:item.version] || [skipped isEqualToString:item.build])) return;
            }
            LPUpdaterController *ctrl = [LPUpdaterController new];
            activeUpdater = ctrl;
            [ctrl presentUpdate:item onHost:target ?: appDelegate.active ?: appDelegate.windows.firstObject];
        });
    }] resume];
}
