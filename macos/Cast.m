#import "Window.h"
#import <Network/Network.h>
#import <Security/Security.h>
#import <arpa/inet.h>
#import <netinet/in.h>

static NSString *const kCastNSConn     = @"urn:x-cast:com.google.cast.tp.connection";
static NSString *const kCastNSHeart    = @"urn:x-cast:com.google.cast.tp.heartbeat";
static NSString *const kCastNSReceiver = @"urn:x-cast:com.google.cast.receiver";
static NSString *const kCastNSMedia    = @"urn:x-cast:com.google.cast.media";
static NSString *const kCastDefaultApp = @"CC1AD845";

static NSDictionary *CastConnectPayload(void) {
    return @{
        LPS("type"): LPS("CONNECT"),
        LPS("origin"): @{},
        LPS("userAgent"): LPS("Redroom/1.15.2"),
        LPS("senderInfo"): @{
            LPS("sdkType"): @2,
            LPS("version"): LPS("15.605.1.3"),
            LPS("browserVersion"): LPS("44.0.2403.30"),
            LPS("platform"): @4,
            LPS("systemVersion"): LPS("Macintosh; Intel Mac OS X 10_15_7"),
            LPS("connectionType"): @1,
        },
    };
}

static dispatch_queue_t CastLogQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("app.redroom.cast.log", DISPATCH_QUEUE_SERIAL); });
    return q;
}

static NSString *CastLogPath(void) {
    NSString *base = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    if (!base.length) return nil;
    NSString *dir = [base stringByAppendingPathComponent:LPS("app.redroom.viewer")];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir stringByAppendingPathComponent:LPS("cast.log")];
}

static void LPCastLogReset(void) {
    dispatch_async(CastLogQueue(), ^{
        NSString *p = CastLogPath();
        if (!p.length) return;
        NSString *hdr = [NSString stringWithFormat:@"=== Redroom Cast Session (%.3f) ===\n", CFAbsoluteTimeGetCurrent()];
        [hdr writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:nil];
    });
}

void LPCastLog(NSString *line) {
    if (!line.length) return;
    double ts = CFAbsoluteTimeGetCurrent();
    NSString *copy = [line copy];
    dispatch_async(CastLogQueue(), ^{
        NSString *p = CastLogPath();
        if (!p.length) return;
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:p];
        if (!fh) {
            [NSData.data writeToFile:p atomically:NO];
            fh = [NSFileHandle fileHandleForWritingAtPath:p];
        }
        if (!fh) return;
        unsigned long long sz = [fh seekToEndOfFile];
        if (sz < 65536) {
            NSString *row = [NSString stringWithFormat:@"[%.3f] %@\n", ts, copy];
            NSData *d = [row dataUsingEncoding:NSUTF8StringEncoding];
            if (d.length) [fh writeData:d];
        }
        [fh closeFile];
    });
}

static NSString *CastDescribeDetailedError(NSNumber *codeNum, NSString *reason) {
    NSInteger c = codeNum ? codeNum.integerValue : 0;
    if (c == 102) return LPS("Chromecast couldn’t decode this video/audio codec (102)");
    if (c == 104) return LPS("Chromecast doesn’t support this codec or format (104)");
    if (c == 110) return LPS("Chromecast media buffer error (110)");
    if (c == 103 || c == 300 || c == 301 || c == 311 || c == 312)
        return [NSString stringWithFormat:@"Chromecast couldn’t reach Mac over Wi-Fi (%ld)", (long)c];
    if (c == 315 || c == 316)
        return [NSString stringWithFormat:@"Chromecast couldn’t parse HLS segment (%ld)", (long)c];
    if (reason.length && c > 0) return [NSString stringWithFormat:@"Chromecast: %@ (%ld)", reason, (long)c];
    if (reason.length) return [NSString stringWithFormat:@"Chromecast: %@", reason];
    if (c > 0) return [NSString stringWithFormat:@"Chromecast couldn’t load media (code %ld)", (long)c];
    return LPS("Chromecast couldn’t load this format");
}

NSNotificationName const LPCastDevicesDidChangeNotification = @"LPCastDevicesDidChangeNotification";

#pragma mark - CastV2 Protobuf Wire Framing (7-Field CastMessage, Zero libprotobuf)

static void AppendVarint(NSMutableData *buf, uint64_t v) {
    uint8_t tmp[10];
    size_t n = 0;
    do {
        uint8_t b = (uint8_t)(v & 0x7F);
        v >>= 7;
        if (v) b |= 0x80;
        tmp[n++] = b;
    } while (v && n < sizeof(tmp));
    [buf appendBytes:tmp length:n];
}

static void AppendProtoString(NSMutableData *buf, uint8_t tag, NSString *s) {
    if (!s) s = @"";
    NSData *utf8 = [s dataUsingEncoding:NSUTF8StringEncoding];
    [buf appendBytes:&tag length:1];
    AppendVarint(buf, utf8.length);
    if (utf8.length) [buf appendData:utf8];
}

NSData *LPCastEncodeMessage(NSString *sourceId, NSString *destId, NSString *ns, NSString *jsonPayload) {
    NSMutableData *body = [NSMutableData dataWithCapacity:128 + jsonPayload.length];
    const uint8_t ver[] = {0x08, 0x00}; // field 1: protocol_version = CASTV2_1_0 (0)
    [body appendBytes:ver length:2];
    AppendProtoString(body, 0x12, sourceId);    // field 2: source_id
    AppendProtoString(body, 0x1A, destId);      // field 3: destination_id
    AppendProtoString(body, 0x22, ns);          // field 4: namespace
    const uint8_t ptype[] = {0x28, 0x00};       // field 5: payload_type = STRING (0)
    [body appendBytes:ptype length:2];
    AppendProtoString(body, 0x32, jsonPayload); // field 6: payload_utf8

    uint32_t blen = (uint32_t)body.length;
    uint8_t hdr[4] = {
        (uint8_t)(blen >> 24), (uint8_t)(blen >> 16),
        (uint8_t)(blen >> 8),  (uint8_t)(blen & 0xFF)
    };
    NSMutableData *frame = [NSMutableData dataWithCapacity:4 + blen];
    [frame appendBytes:hdr length:4];
    [frame appendData:body];
    return frame;
}

static BOOL ReadVarint(const uint8_t *b, size_t len, size_t *pos, uint64_t *out) {
    uint64_t v = 0;
    int shift = 0;
    while (*pos < len && shift < 64) {
        uint8_t c = b[(*pos)++];
        v |= (uint64_t)(c & 0x7F) << shift;
        if (!(c & 0x80)) { *out = v; return YES; }
        shift += 7;
    }
    return NO;
}

BOOL LPCastDecodeMessage(const uint8_t *bytes, size_t len,
                         NSString **outSource, NSString **outDest,
                         NSString **outNs, NSString **outPayload) {
    if (!bytes || !len) return NO;
    NSString *src = @"", *dst = @"", *ns = @"", *pay = @"";
    size_t pos = 0;
    while (pos < len) {
        uint64_t tag = 0;
        if (!ReadVarint(bytes, len, &pos, &tag)) return NO;
        uint32_t field = (uint32_t)(tag >> 3);
        uint32_t wire  = (uint32_t)(tag & 0x07);
        if (wire == 0) {
            uint64_t dummy = 0;
            if (!ReadVarint(bytes, len, &pos, &dummy)) return NO;
        } else if (wire == 2) {
            uint64_t slen = 0;
            if (!ReadVarint(bytes, len, &pos, &slen) || pos + slen > len) return NO;
            if (field == 2 || field == 3 || field == 4 || field == 6) {
                NSString *s = [[NSString alloc] initWithBytes:bytes + pos length:(size_t)slen encoding:NSUTF8StringEncoding] ?: @"";
                if (field == 2) src = s;
                else if (field == 3) dst = s;
                else if (field == 4) ns = s;
                else if (field == 6) pay = s;
            }
            pos += (size_t)slen;
        } else if (wire == 5) {
            if (pos + 4 > len) return NO;
            pos += 4;
        } else if (wire == 1) {
            if (pos + 8 > len) return NO;
            pos += 8;
        } else {
            return NO;
        }
    }
    if (outSource)  *outSource  = src;
    if (outDest)    *outDest    = dst;
    if (outNs)      *outNs      = ns;
    if (outPayload) *outPayload = pay;
    return ns.length > 0;
}

#pragma mark - Crisp Vector Google Cast Glyph

NSImage *LPCastGlyphImage(BOOL active) {
    NSImage *img = [NSImage imageWithSize:NSMakeSize(17, 14) flipped:NO drawingHandler:^BOOL(NSRect r) {
        [NSColor.whiteColor setStroke];
        [NSColor.whiteColor setFill];
        // Outer TV frame with open bottom-left corner for Cast waves
        NSBezierPath *box = [NSBezierPath bezierPath];
        box.lineWidth = 1.4;
        box.lineCapStyle = NSLineCapStyleRound;
        box.lineJoinStyle = NSLineJoinStyleRound;
        [box moveToPoint:NSMakePoint(1.5, 9.8)];
        [box lineToPoint:NSMakePoint(1.5, 11.8)];
        [box curveToPoint:NSMakePoint(2.8, 13.0) controlPoint1:NSMakePoint(1.5, 12.6) controlPoint2:NSMakePoint(2.0, 13.0)];
        [box lineToPoint:NSMakePoint(14.2, 13.0)];
        [box curveToPoint:NSMakePoint(15.5, 11.8) controlPoint1:NSMakePoint(15.0, 13.0) controlPoint2:NSMakePoint(15.5, 12.6)];
        [box lineToPoint:NSMakePoint(15.5, 2.5)];
        [box curveToPoint:NSMakePoint(14.2, 1.2) controlPoint1:NSMakePoint(15.5, 1.7) controlPoint2:NSMakePoint(15.0, 1.2)];
        [box lineToPoint:NSMakePoint(9.8, 1.2)];
        [box stroke];

        if (active) {
            NSBezierPath *fill = [NSBezierPath bezierPathWithRoundedRect:NSMakeRect(3.6, 3.3, 9.8, 7.6) xRadius:1.0 yRadius:1.0];
            [[NSColor colorWithWhite:1 alpha:0.35] setFill];
            [fill fill];
            [NSColor.whiteColor setFill];
        }

        // Bottom-left Cast dot + two concentric quarter-arcs
        [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(1.2, 1.0, 2.2, 2.2)] fill];
        for (int k = 0; k < 2; k++) {
            CGFloat rad = k == 0 ? 4.2 : 7.0;
            NSBezierPath *arc = [NSBezierPath bezierPath];
            arc.lineWidth = 1.35;
            arc.lineCapStyle = NSLineCapStyleRound;
            [arc appendBezierPathWithArcWithCenter:NSMakePoint(1.6, 1.4) radius:rad startAngle:0 endAngle:90];
            [arc stroke];
        }
        return YES;
    }];
    img.template = YES;
    return img;
}

#pragma mark - Bonjour / mDNS Google Cast Discovery

@implementation LPCastDevice
@end

LP_DIRECT_MEMBERS
@interface LPCastManager () <NSNetServiceBrowserDelegate, NSNetServiceDelegate>
@end

@implementation LPCastManager {
    NSNetServiceBrowser *_browser;
    NSMutableArray<NSNetService *> *_pending;
    NSMutableDictionary<NSString *, LPCastDevice *> *_byId;
    NSMutableDictionary<NSString *, NSString *> *_svcToId;
    BOOL _started;
}

+ (instancetype)shared {
    static LPCastManager *mgr;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ mgr = [LPCastManager new]; });
    return mgr;
}

- (instancetype)init {
    if ((self = [super init])) {
        _pending = [NSMutableArray array];
        _byId = [NSMutableDictionary dictionary];
        _svcToId = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)startDiscovery {
    if (_started) return;
    _started = YES;
    _browser = [NSNetServiceBrowser new];
    _browser.delegate = self;
    [_browser searchForServicesOfType:LPS("_googlecast._tcp.") inDomain:LPS("local.")];
}

- (void)stopDiscovery {
    if (!_started) return;
    _started = NO;
    [_browser stop];
    _browser.delegate = nil;
    _browser = nil;
    for (NSNetService *s in _pending) { [s stop]; s.delegate = nil; }
    [_pending removeAllObjects];
}

- (NSArray<LPCastDevice *> *)devices {
    return [_byId.allValues sortedArrayUsingComparator:^NSComparisonResult(LPCastDevice *a, LPCastDevice *b) {
        return [a.name localizedStandardCompare:b.name];
    }];
}

- (BOOL)hasDevices { return _byId.count > 0; }

- (void)notifyChange {
    [NSNotificationCenter.defaultCenter postNotificationName:LPCastDevicesDidChangeNotification object:self];
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)browser didFindService:(NSNetService *)service moreComing:(BOOL)more {
    [_pending addObject:service];
    service.delegate = self;
    [service resolveWithTimeout:5.0];
}

- (void)netServiceBrowser:(NSNetServiceBrowser *)browser didRemoveService:(NSNetService *)service moreComing:(BOOL)more {
    [_pending removeObject:service];
    NSString *did = _svcToId[service.name];
    if (did.length) {
        [_svcToId removeObjectForKey:service.name];
        [_byId removeObjectForKey:did];
        [self notifyChange];
    }
}

- (void)netServiceDidResolveAddress:(NSNetService *)service {
    NSString *ip = nil;
    uint16_t port = (uint16_t)(service.port > 0 ? service.port : 8009);
    for (NSData *addrData in service.addresses) {
        const struct sockaddr *sa = (const struct sockaddr *)addrData.bytes;
        if (addrData.length >= sizeof(struct sockaddr_in) && sa->sa_family == AF_INET) {
            const struct sockaddr_in *sin = (const struct sockaddr_in *)sa;
            char buf[INET_ADDRSTRLEN];
            if (inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf))) {
                if (strncmp(buf, "169.254.", 8) == 0) continue;
                ip = LPS(buf);
                if (sin->sin_port) port = ntohs(sin->sin_port);
                break;
            }
        }
    }
    if (!ip.length) return;

    NSDictionary<NSString *, NSData *> *txt = [NSNetService dictionaryFromTXTRecordData:service.TXTRecordData];
    NSString *(^txtStr)(const char *) = ^NSString *(const char *k) {
        NSData *d = txt[LPS(k)];
        return d.length ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : nil;
    };
    NSString *fn = txtStr("fn") ?: service.name;
    NSString *md = txtStr("md") ?: LPS("Chromecast");
    NSString *did = txtStr("id") ?: [NSString stringWithFormat:@"%@:%u", ip, port];
    NSString *ca = txtStr("ca");
    // Skip speaker groups or cast audio-only devices if ca explicitly lacks video bit (0x01),
    // but still keep them for audio casting!
    BOOL hasVideo = ca.length ? (([ca integerValue] & 1) != 0) : YES;

    LPCastDevice *dev = [LPCastDevice new];
    dev.deviceID = did;
    dev.name = fn;
    dev.model = md;
    dev.host = ip;
    dev.port = port;
    dev.supportsVideo = hasVideo;

    _byId[did] = dev;
    _svcToId[service.name] = did;
    [self notifyChange];
}

- (void)netService:(NSNetService *)sender didNotResolve:(NSDictionary<NSString *, NSNumber *> *)errorDict {
    [_pending removeObject:sender];
}
@end

#pragma mark - CastV2 TLS Session & Media Controller

@implementation LPCastSession {
    LPCastDevice *_device;
    NSString *_senderId;
    nw_connection_t _conn;
    dispatch_queue_t _netQueue;
    NSMutableData *_rxBuf;
    NSString *_transportId;
    NSString *_sessionId;
    NSInteger _mediaSessionId;
    NSInteger _reqId;
    BOOL _connected;
    BOOL _mediaConnected;
    BOOL _mediaChannelReady;
    BOOL _closed;
    BOOL _hadPlayingOrBuffering;
    BOOL _didRetryLoad;
    NSDictionary *_pendingLoad;
    NSDictionary *_lastSentLoad;

    NSString *_playerState;
    double _reportedTime;
    double _reportedDuration;
    CFAbsoluteTime _reportedAt;
    float _playbackRate;
    float _volumeLevel;
    BOOL _muted;
    NSArray<NSNumber *> *_activeTrackIDs;

    dispatch_source_t _heartbeatTimer;
    dispatch_source_t _pollTimer;
    CFAbsoluteTime _lastRxAt;
}

- (instancetype)init {
    if ((self = [super init])) {
        _senderId = [NSString stringWithFormat:@"sender-%08x", arc4random()];
        _netQueue = dispatch_queue_create("app.redroom.cast.net", DISPATCH_QUEUE_SERIAL);
        _rxBuf = [NSMutableData dataWithCapacity:8192];
        _playerState = LPS("IDLE");
        _playbackRate = 1.0f;
        _volumeLevel = 1.0f;
    }
    return self;
}

- (void)dealloc {
    _closed = YES;
    if (_heartbeatTimer) { dispatch_source_cancel(_heartbeatTimer); _heartbeatTimer = nil; }
    if (_pollTimer) { dispatch_source_cancel(_pollTimer); _pollTimer = nil; }
    if (_conn) { nw_connection_cancel(_conn); _conn = nil; }
}

- (LPCastDevice *)device { return _device; }
- (BOOL)isConnected { return _connected && !_closed; }
- (BOOL)isReadyForMedia { return _connected && _mediaConnected && !_closed; }
- (NSString *)playerState { return _playerState ?: LPS("IDLE"); }
- (BOOL)isPlaying { return [_playerState isEqualToString:LPS("PLAYING")]; }
- (BOOL)isBuffering { return [_playerState isEqualToString:LPS("BUFFERING")] || (_connected && !_mediaConnected); }
- (double)duration { return _reportedDuration; }
- (float)volumeLevel { return _volumeLevel; }
- (BOOL)isMuted { return _muted; }
- (NSArray<NSNumber *> *)activeTrackIDs { return _activeTrackIDs ?: @[]; }

- (double)currentTime {
    if ([_playerState isEqualToString:LPS("PLAYING")] && _reportedAt > 0) {
        double dt = MAX(0.0, CFAbsoluteTimeGetCurrent() - _reportedAt);
        double est = _reportedTime + dt * (_playbackRate > 0 ? _playbackRate : 1.0f);
        return _reportedDuration > 0 ? MIN(_reportedDuration, est) : est;
    }
    return MAX(0.0, _reportedTime);
}

- (NSInteger)nextReqId { return ++_reqId; }

- (void)sendJSON:(NSDictionary *)obj toDest:(NSString *)dest ns:(NSString *)ns {
    if (_closed || !_conn || !obj || !dest.length || !ns.length) return;
    NSData *jdata = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
    if (!jdata.length) return;
    NSString *jstr = [[NSString alloc] initWithData:jdata encoding:NSUTF8StringEncoding];
    if (!jstr) return;
    NSData *frame = LPCastEncodeMessage(_senderId, dest, ns, jstr);
    if (![ns isEqualToString:kCastNSHeart]) {
        NSString *t = [obj[LPS("type")] isKindOfClass:NSString.class] ? obj[LPS("type")] : @"?";
        if ([t isEqualToString:LPS("LOAD")] || [t isEqualToString:LPS("LAUNCH")]) {
            LPCastLog([NSString stringWithFormat:@"TX -> %@ [%@] %@", dest, ns, jstr]);
        } else {
            LPCastLog([NSString stringWithFormat:@"TX -> %@ [%@] %@", dest, ns, t]);
        }
    }
    dispatch_data_t ddata = dispatch_data_create(frame.bytes, frame.length, _netQueue, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    nw_connection_send(_conn, ddata, NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, true, ^(nw_error_t err) {
        (void)err;
    });
}

- (void)flushPendingLoadOnNetQueue {
    if (_closed || !_mediaConnected || !_transportId.length || !_pendingLoad) return;
    NSMutableDictionary *load = [_pendingLoad mutableCopy];
    _pendingLoad = nil;
    _lastSentLoad = [load copy];
    load[LPS("requestId")] = @([self nextReqId]);
    if (_sessionId.length) load[LPS("sessionId")] = _sessionId;
    [self sendJSON:load toDest:_transportId ns:kCastNSMedia];
}

- (BOOL)tryFallbackLoadRetryOnNetQueue:(NSString *)reason code:(NSNumber *)code {
    if (_closed || _didRetryLoad || _hadPlayingOrBuffering || !_lastSentLoad || !_transportId.length) return NO;
    NSDictionary *origMedia = [_lastSentLoad[LPS("media")] isKindOfClass:NSDictionary.class] ? _lastSentLoad[LPS("media")] : nil;
    NSString *cid = [origMedia[LPS("contentId")] isKindOfClass:NSString.class] ? origMedia[LPS("contentId")] : nil;
    if (!cid.length) return NO;

    BOOL hadTracks = ([origMedia[LPS("tracks")] isKindOfClass:NSArray.class] && [origMedia[LPS("tracks")] count] > 0) ||
                     (_lastSentLoad[LPS("activeTrackIds")] != nil);
    BOOL isCastMaster = [cid containsString:LPS("/cast.m3u8")];
    BOOL isHls = [cid containsString:LPS(".m3u8")];
    if (!hadTracks && !isHls) return NO;

    _didRetryLoad = YES;
    NSMutableDictionary *retryMedia = [origMedia mutableCopy];
    [retryMedia removeObjectForKey:LPS("tracks")];
    if (isCastMaster) {
        // Bypass master playlist CODECS checks by loading the clean single-variant media playlist directly.
        NSString *directIdx = [cid stringByReplacingOccurrencesOfString:LPS("/cast.m3u8") withString:LPS("/cast_index.m3u8")];
        retryMedia[LPS("contentId")] = directIdx;
        retryMedia[LPS("contentUrl")] = directIdx;
    }
    if (isHls) {
        retryMedia[LPS("contentType")] = LPS("application/vnd.apple.mpegurl");
        retryMedia[LPS("hlsSegmentFormat")] = LPS("fmp4");
        retryMedia[LPS("hlsVideoSegmentFormat")] = LPS("fmp4");
    }

    NSMutableDictionary *retry = [_lastSentLoad mutableCopy];
    retry[LPS("media")] = retryMedia;
    [retry removeObjectForKey:LPS("activeTrackIds")];
    [retry removeObjectForKey:LPS("playbackRate")];
    retry[LPS("requestId")] = @([self nextReqId]);
    if (_sessionId.length) retry[LPS("sessionId")] = _sessionId;
    _lastSentLoad = [retry copy];

    LPCastLog([NSString stringWithFormat:@"Retrying LOAD after error (%@ / %@) with fallback playlist", reason ?: @"-", code ?: @0]);
    NSString *targetTid = _transportId;
    __weak LPCastSession *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), _netQueue, ^{
        LPCastSession *s = weakSelf;
        if (!s || s->_closed || ![s->_transportId isEqualToString:targetTid]) return;
        [s sendJSON:retry toDest:targetTid ns:kCastNSMedia];
    });
    return YES;
}

- (void)startTimersOnNetQueue {
    __weak LPCastSession *weakSelf = self;
    _heartbeatTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _netQueue);
    dispatch_source_set_timer(_heartbeatTimer, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC),
                              5 * NSEC_PER_SEC, 500 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(_heartbeatTimer, ^{
        LPCastSession *s = weakSelf;
        if (!s || s->_closed) return;
        if (s->_lastRxAt > 0 && (CFAbsoluteTimeGetCurrent() - s->_lastRxAt) > 18.0) {
            [s handleDisconnectWithReason:LPS("Chromecast connection timed out")];
            return;
        }
        [s sendJSON:@{LPS("type"): LPS("PING")} toDest:LPS("receiver-0") ns:kCastNSHeart];
    });
    dispatch_resume(_heartbeatTimer);

    _pollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _netQueue);
    dispatch_source_set_timer(_pollTimer, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                              2 * NSEC_PER_SEC, 300 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(_pollTimer, ^{
        LPCastSession *s = weakSelf;
        if (!s || s->_closed || !s->_mediaConnected || !s->_transportId.length) return;
        if ([s->_playerState isEqualToString:LPS("PLAYING")] || [s->_playerState isEqualToString:LPS("BUFFERING")]) {
            [s sendJSON:@{LPS("type"): LPS("GET_STATUS"), LPS("requestId"): @([s nextReqId])}
                 toDest:s->_transportId ns:kCastNSMedia];
        }
    });
    dispatch_resume(_pollTimer);
}

- (void)scheduleReceiveOnNetQueue {
    if (_closed || !_conn) return;
    __weak LPCastSession *weakSelf = self;
    nw_connection_receive(_conn, 1, 65536, ^(dispatch_data_t content, nw_content_context_t ctx, bool isComplete, nw_error_t err) {
        LPCastSession *s = weakSelf;
        if (!s || s->_closed) return;
        if (content) {
            s->_lastRxAt = CFAbsoluteTimeGetCurrent();
            dispatch_data_apply(content, ^bool(dispatch_data_t region, size_t offset, const void *buffer, size_t size) {
                [s->_rxBuf appendBytes:buffer length:size];
                return true;
            });
            [s drainFramesOnNetQueue];
        }
        if (err || isComplete) {
            [s handleDisconnectWithReason:err ? LPS("Disconnected from Chromecast") : nil];
            return;
        }
        [s scheduleReceiveOnNetQueue];
    });
}

- (void)drainFramesOnNetQueue {
    while (_rxBuf.length >= 4) {
        const uint8_t *b = (const uint8_t *)_rxBuf.bytes;
        uint32_t flen = ((uint32_t)b[0] << 24) | ((uint32_t)b[1] << 16) | ((uint32_t)b[2] << 8) | b[3];
        if (flen > 2 * 1024 * 1024) {
            [self handleDisconnectWithReason:LPS("Invalid CastV2 frame")];
            return;
        }
        if (_rxBuf.length < 4 + flen) break;
        NSString *src = nil, *dst = nil, *ns = nil, *payload = nil;
        BOOL ok = LPCastDecodeMessage(b + 4, flen, &src, &dst, &ns, &payload);
        [_rxBuf replaceBytesInRange:NSMakeRange(0, 4 + flen) withBytes:NULL length:0];
        if (ok && payload.length) [self handleMessageFrom:src ns:ns json:payload];
    }
}

- (void)handleMessageFrom:(NSString *)src ns:(NSString *)ns json:(NSString *)json {
    NSDictionary *msg = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding]
                                                        options:0 error:nil];
    if (![msg isKindOfClass:NSDictionary.class]) return;
    NSString *type = [msg[LPS("type")] isKindOfClass:NSString.class] ? msg[LPS("type")] : @"";

    if ([ns isEqualToString:kCastNSHeart]) {
        if ([type isEqualToString:LPS("PING")]) {
            [self sendJSON:@{LPS("type"): LPS("PONG")} toDest:src.length ? src : LPS("receiver-0") ns:kCastNSHeart];
        }
        return;
    }

    LPCastLog([NSString stringWithFormat:@"RX <- %@ [%@] %@", src ?: @"", ns, json]);

    if ([ns isEqualToString:kCastNSConn] && [type isEqualToString:LPS("CLOSE")]) {
        // Ignore stale CLOSE notifications from unrelated/previous apps while CC1AD845 is launching.
        BOOL isReceiver = (!src.length || [src isEqualToString:LPS("receiver-0")]);
        BOOL isOurApp = (_transportId.length && [src isEqualToString:_transportId]);
        if (!isReceiver && !isOurApp) return;
        if (isOurApp) {
            _mediaConnected = NO;
            _mediaChannelReady = NO;
            _transportId = nil;
            _mediaSessionId = 0;
        }
        [self handleDisconnectWithReason:LPS("Chromecast session closed")];
        return;
    }

    if ([ns isEqualToString:kCastNSReceiver]) {
        if ([type isEqualToString:LPS("LAUNCH_ERROR")] || [type isEqualToString:LPS("INVALID_REQUEST")]) {
            NSLog(@"Redroom Cast receiver error (%@): %@", type, json);
            NSString *reason = [msg[LPS("reason")] isKindOfClass:NSString.class] ? msg[LPS("reason")] : type;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self.onError) self.onError([LPS("Chromecast error: ") stringByAppendingString:reason]);
            });
            return;
        }
        if ([type isEqualToString:LPS("RECEIVER_STATUS")]) {
        NSDictionary *status = [msg[LPS("status")] isKindOfClass:NSDictionary.class] ? msg[LPS("status")] : nil;
        NSDictionary *vol = [status[LPS("volume")] isKindOfClass:NSDictionary.class] ? status[LPS("volume")] : nil;
        if (vol) {
            if ([vol[LPS("level")] respondsToSelector:@selector(floatValue)]) _volumeLevel = [vol[LPS("level")] floatValue];
            if ([vol[LPS("muted")] respondsToSelector:@selector(boolValue)]) _muted = [vol[LPS("muted")] boolValue];
        }
        NSArray *apps = [status[LPS("applications")] isKindOfClass:NSArray.class] ? status[LPS("applications")] : nil;
        NSDictionary *ourApp = nil;
        for (NSDictionary *a in apps) {
            if ([a isKindOfClass:NSDictionary.class] && [a[LPS("appId")] isEqual:kCastDefaultApp]) {
                ourApp = a;
                break;
            }
        }
        if (ourApp) {
            NSString *tid = [ourApp[LPS("transportId")] isKindOfClass:NSString.class] ? ourApp[LPS("transportId")] : nil;
            NSString *sid = [ourApp[LPS("sessionId")] isKindOfClass:NSString.class] ? ourApp[LPS("sessionId")] : nil;
            if (tid.length && ![tid isEqualToString:_transportId]) {
                _transportId = tid;
                _sessionId = sid;
                _mediaConnected = YES;
                _mediaChannelReady = NO;
                [self sendJSON:CastConnectPayload() toDest:_transportId ns:kCastNSConn];
                // Probe media channel with GET_STATUS so we flush LOAD as soon as CAF JS finishes booting
                // (with a 0.9s fallback timer in case firmware doesn't answer empty GET_STATUS).
                [self sendJSON:@{LPS("type"): LPS("GET_STATUS"), LPS("requestId"): @([self nextReqId])}
                        toDest:_transportId ns:kCastNSMedia];
                NSString *targetTid = _transportId;
                __weak LPCastSession *weakSelf = self;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.90 * NSEC_PER_SEC)), _netQueue, ^{
                    LPCastSession *s = weakSelf;
                    if (!s || s->_closed || ![s->_transportId isEqualToString:targetTid]) return;
                    if (!s->_mediaChannelReady) {
                        s->_mediaChannelReady = YES;
                        [s flushPendingLoadOnNetQueue];
                    }
                });
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self.onReady) self.onReady();
                    if (self.onStatusUpdate) self.onStatusUpdate();
                });
                return;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.onStatusUpdate) self.onStatusUpdate();
        });
        return;
        }
    }

    if ([ns isEqualToString:kCastNSMedia]) {
        if (!_mediaChannelReady && _transportId.length && [src isEqualToString:_transportId]) {
            _mediaChannelReady = YES;
            if (_pendingLoad) [self flushPendingLoadOnNetQueue];
        }
        if ([type isEqualToString:LPS("LOAD_FAILED")] || [type isEqualToString:LPS("INVALID_REQUEST")] ||
            [type isEqualToString:LPS("ERROR")] || [type isEqualToString:LPS("INVALID_PLAYER_STATE")]) {
            NSLog(@"Redroom Cast media error (%@): %@", type, json);
            NSString *reason = [msg[LPS("reason")] isKindOfClass:NSString.class] ? msg[LPS("reason")] : nil;
            NSNumber *code = [msg[LPS("detailedErrorCode")] isKindOfClass:NSNumber.class] ? msg[LPS("detailedErrorCode")] : nil;
            if (!code && [msg[LPS("error")] isKindOfClass:NSDictionary.class]) {
                id ec = msg[LPS("error")][LPS("detailedErrorCode")];
                if ([ec isKindOfClass:NSNumber.class]) code = ec;
            }
            if ([self tryFallbackLoadRetryOnNetQueue:reason code:code]) return;
            NSString *desc = CastDescribeDetailedError(code, reason);
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self.onError) self.onError(desc);
            });
            return;
        }
        if ([type isEqualToString:LPS("MEDIA_STATUS")]) {
            NSArray *stArr = [msg[LPS("status")] isKindOfClass:NSArray.class] ? msg[LPS("status")] : nil;
            NSDictionary *st = (stArr.count && [stArr.firstObject isKindOfClass:NSDictionary.class]) ? stArr.firstObject : nil;
            if (!st) return;
            if ([st[LPS("mediaSessionId")] respondsToSelector:@selector(integerValue)])
                _mediaSessionId = [st[LPS("mediaSessionId")] integerValue];
            NSString *pState = [st[LPS("playerState")] isKindOfClass:NSString.class] ? st[LPS("playerState")] : LPS("IDLE");
            NSString *idleReason = [st[LPS("idleReason")] isKindOfClass:NSString.class] ? st[LPS("idleReason")] : nil;
            if ([st[LPS("currentTime")] respondsToSelector:@selector(doubleValue)]) {
                _reportedTime = [st[LPS("currentTime")] doubleValue];
                _reportedAt = CFAbsoluteTimeGetCurrent();
            }
            if ([st[LPS("playbackRate")] respondsToSelector:@selector(floatValue)])
                _playbackRate = [st[LPS("playbackRate")] floatValue];
            NSDictionary *media = [st[LPS("media")] isKindOfClass:NSDictionary.class] ? st[LPS("media")] : nil;
            if ([media[LPS("duration")] respondsToSelector:@selector(doubleValue)]) {
                double d = [media[LPS("duration")] doubleValue];
                if (isfinite(d) && d > 0) _reportedDuration = d;
            }
            if ([st[LPS("activeTrackIds")] isKindOfClass:NSArray.class]) {
                _activeTrackIDs = st[LPS("activeTrackIds")];
            }
            if ([pState isEqualToString:LPS("PLAYING")] || [pState isEqualToString:LPS("BUFFERING")]) {
                _hadPlayingOrBuffering = YES;
            }
            BOOL finished = _hadPlayingOrBuffering && [pState isEqualToString:LPS("IDLE")] &&
                            [idleReason isEqualToString:LPS("FINISHED")];
            BOOL errored  = [pState isEqualToString:LPS("IDLE")] && [idleReason isEqualToString:LPS("ERROR")];
            if (errored && [self tryFallbackLoadRetryOnNetQueue:LPS("IDLE_ERROR") code:nil]) return;
            if (finished) _hadPlayingOrBuffering = NO;
            _playerState = pState;

            dispatch_async(dispatch_get_main_queue(), ^{
                if (self.onStatusUpdate) self.onStatusUpdate();
                if (errored && self.onError) self.onError(LPS("Chromecast playback error"));
                if (finished && self.onMediaFinished) self.onMediaFinished();
            });
        }
    }
}

- (void)handleDisconnectWithReason:(NSString *)reason {
    if (_closed) return;
    _closed = YES;
    _connected = NO;
    _mediaConnected = NO;
    if (_heartbeatTimer) { dispatch_source_cancel(_heartbeatTimer); _heartbeatTimer = nil; }
    if (_pollTimer) { dispatch_source_cancel(_pollTimer); _pollTimer = nil; }
    if (_conn) { nw_connection_cancel(_conn); _conn = nil; }
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self.onDisconnect) self.onDisconnect(reason);
    });
}

- (void)connectToDevice:(LPCastDevice *)device {
    if (!device || !device.host.length) return;
    _device = device;
    _closed = NO;
    _connected = NO;
    _mediaConnected = NO;
    _mediaChannelReady = NO;
    _didRetryLoad = NO;
    _transportId = nil;
    _sessionId = nil;
    _mediaSessionId = 0;
    _hadPlayingOrBuffering = NO;
    _lastSentLoad = nil;
    _lastRxAt = CFAbsoluteTimeGetCurrent();
    LPCastLogReset();
    LPCastLog([NSString stringWithFormat:@"Connecting to %@ (%@) at %@:%u sender=%@",
               device.name ?: @"?", device.model ?: @"?", device.host, device.port ?: 8009, _senderId]);

    char portBuf[16];
    snprintf(portBuf, sizeof(portBuf), "%u", device.port ?: 8009);
    nw_endpoint_t ep = nw_endpoint_create_host(device.host.UTF8String, portBuf);
    nw_parameters_configure_protocol_block_t tlsCfg = ^(nw_protocol_options_t tlsOpts) {
        sec_protocol_options_t sec = nw_tls_copy_sec_protocol_options(tlsOpts);
        sec_protocol_options_set_min_tls_protocol_version(sec, tls_protocol_version_TLSv12);
        // Google Cast devices use self-signed device certificates on the local LAN.
        sec_protocol_options_set_verify_block(sec, ^(sec_protocol_metadata_t meta, sec_trust_t trust,
                                                     sec_protocol_verify_complete_t complete) {
            complete(true);
        }, self->_netQueue);
    };
    nw_parameters_t params = nw_parameters_create_secure_tcp(tlsCfg, NW_PARAMETERS_DEFAULT_CONFIGURATION);
    _conn = nw_connection_create(ep, params);
    nw_connection_set_queue(_conn, _netQueue);

    __weak LPCastSession *weakSelf = self;
    nw_connection_set_state_changed_handler(_conn, ^(nw_connection_state_t state, nw_error_t err) {
        LPCastSession *s = weakSelf;
        if (!s || s->_closed) return;
        if (state == nw_connection_state_ready) {
            s->_connected = YES;
            s->_lastRxAt = CFAbsoluteTimeGetCurrent();
            [s startTimersOnNetQueue];
            [s scheduleReceiveOnNetQueue];
            [s sendJSON:CastConnectPayload() toDest:LPS("receiver-0") ns:kCastNSConn];
            [s sendJSON:@{LPS("type"): LPS("LAUNCH"), LPS("requestId"): @([s nextReqId]), LPS("appId"): kCastDefaultApp}
                 toDest:LPS("receiver-0") ns:kCastNSReceiver];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (s.onStatusUpdate) s.onStatusUpdate();
            });
        } else if (state == nw_connection_state_failed || state == nw_connection_state_cancelled) {
            [s handleDisconnectWithReason:LPS("Couldn’t connect to Chromecast")];
        }
    });
    nw_connection_start(_conn);
}

- (void)loadMediaURL:(NSURL *)url
         contentType:(NSString *)contentType
               isHls:(BOOL)isHls
             isPhoto:(BOOL)isPhoto
             isAudio:(BOOL)isAudio
               title:(NSString *)title
            subtitle:(NSString *)subtitle
          artworkURL:(NSURL *)artworkURL
            duration:(double)duration
           startTime:(double)startTime
            autoplay:(BOOL)autoplay
        playbackRate:(float)rate
              tracks:(NSArray<NSDictionary *> *)tracks
      activeTrackIDs:(NSArray<NSNumber *> *)activeTrackIDs {
    if (!url) return;
    NSMutableDictionary *meta = [NSMutableDictionary dictionary];
    meta[LPS("metadataType")] = isPhoto ? @4 : (isAudio ? @3 : @1);
    if (title.length) meta[LPS("title")] = title;
    if (subtitle.length) meta[isAudio ? LPS("artist") : LPS("subtitle")] = subtitle;
    if (artworkURL) meta[LPS("images")] = @[@{LPS("url"): artworkURL.absoluteString}];

    NSMutableDictionary *media = [NSMutableDictionary dictionary];
    media[LPS("contentId")] = url.absoluteString;
    media[LPS("contentUrl")] = url.absoluteString;
    media[LPS("contentType")] = contentType.length ? contentType : (isHls ? LPS("application/x-mpegurl") : LPS("video/mp4"));
    media[LPS("streamType")] = isPhoto ? LPS("NONE") : LPS("BUFFERED");
    media[LPS("metadata")] = meta;
    if (isfinite(duration) && duration > 0 && !isPhoto) media[LPS("duration")] = @(duration);
    if (isHls) {
        // Verified in Google's cast_receiver_framework.js: CAF wire enum values for FMP4 are lowercase "fmp4".
        media[LPS("hlsSegmentFormat")] = LPS("fmp4");
        media[LPS("hlsVideoSegmentFormat")] = LPS("fmp4");
    }
    BOOL attachTracks = (tracks.count > 0 && !isPhoto && !isAudio);
    if (attachTracks) {
        media[LPS("tracks")] = tracks;
    }

    NSMutableDictionary *payload = [NSMutableDictionary dictionary];
    payload[LPS("type")] = LPS("LOAD");
    payload[LPS("media")] = media;
    payload[LPS("autoplay")] = @(autoplay);
    if (!isPhoto) {
        double safeStart = (isfinite(startTime) && startTime > 0) ? startTime : 0.0;
        payload[LPS("currentTime")] = @(safeStart);
        float clampedRate = MAX(0.5f, MIN(2.0f, rate > 0 ? rate : 1.0f));
        if (fabsf(clampedRate - 1.0f) > 0.01f) payload[LPS("playbackRate")] = @(clampedRate);
        if (attachTracks && activeTrackIDs.count) payload[LPS("activeTrackIds")] = activeTrackIDs;
    }

    dispatch_async(_netQueue, ^{
        if (self->_closed) return;
        self->_hadPlayingOrBuffering = NO;
        self->_didRetryLoad = NO;
        self->_reportedTime = (isfinite(startTime) && startTime > 0) ? startTime : 0.0;
        self->_reportedDuration = (isfinite(duration) && duration > 0) ? duration : 0.0;
        self->_reportedAt = CFAbsoluteTimeGetCurrent();
        self->_playerState = isPhoto ? LPS("PLAYING") : LPS("BUFFERING");
        self->_activeTrackIDs = (attachTracks && activeTrackIDs.count) ? activeTrackIDs : @[];
        self->_pendingLoad = payload;
        if (self->_mediaConnected && self->_mediaChannelReady && self->_transportId.length) {
            [self flushPendingLoadOnNetQueue];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.onStatusUpdate) self.onStatusUpdate();
        });
    });
}

- (void)play {
    dispatch_async(_netQueue, ^{
        if (self->_closed || !self->_transportId.length || !self->_mediaSessionId) return;
        [self sendJSON:@{LPS("type"): LPS("PLAY"), LPS("requestId"): @([self nextReqId]),
                         LPS("mediaSessionId"): @(self->_mediaSessionId)}
                toDest:self->_transportId ns:kCastNSMedia];
    });
}

- (void)pause {
    dispatch_async(_netQueue, ^{
        if (self->_closed || !self->_transportId.length || !self->_mediaSessionId) return;
        [self sendJSON:@{LPS("type"): LPS("PAUSE"), LPS("requestId"): @([self nextReqId]),
                         LPS("mediaSessionId"): @(self->_mediaSessionId)}
                toDest:self->_transportId ns:kCastNSMedia];
    });
}

- (void)seekTo:(double)seconds {
    dispatch_async(_netQueue, ^{
        if (self->_closed || !self->_transportId.length || !self->_mediaSessionId) return;
        double t = MAX(0.0, seconds);
        self->_reportedTime = t;
        self->_reportedAt = CFAbsoluteTimeGetCurrent();
        [self sendJSON:@{LPS("type"): LPS("SEEK"), LPS("requestId"): @([self nextReqId]),
                         LPS("mediaSessionId"): @(self->_mediaSessionId),
                         LPS("currentTime"): @(t)}
                toDest:self->_transportId ns:kCastNSMedia];
    });
}

- (void)setPlaybackRate:(float)rate {
    dispatch_async(_netQueue, ^{
        if (self->_closed || !self->_transportId.length || !self->_mediaSessionId) return;
        float clamped = MAX(0.5f, MIN(2.0f, rate));
        self->_playbackRate = clamped;
        [self sendJSON:@{LPS("type"): LPS("SET_PLAYBACK_RATE"), LPS("requestId"): @([self nextReqId]),
                         LPS("mediaSessionId"): @(self->_mediaSessionId),
                         LPS("playbackRate"): @(clamped)}
                toDest:self->_transportId ns:kCastNSMedia];
    });
}

- (void)setVolume:(float)level muted:(BOOL)muted {
    dispatch_async(_netQueue, ^{
        if (self->_closed || !self->_connected) return;
        float clamped = MAX(0.0f, MIN(1.0f, level));
        self->_volumeLevel = clamped;
        self->_muted = muted;
        [self sendJSON:@{LPS("type"): LPS("SET_VOLUME"), LPS("requestId"): @([self nextReqId]),
                         LPS("volume"): @{LPS("level"): @(clamped), LPS("muted"): @(muted)}}
                toDest:LPS("receiver-0") ns:kCastNSReceiver];
    });
}

- (void)setActiveTrackIDs:(NSArray<NSNumber *> *)trackIDs {
    dispatch_async(_netQueue, ^{
        if (self->_closed || !self->_transportId.length || !self->_mediaSessionId) return;
        NSArray *ids = trackIDs ?: @[];
        self->_activeTrackIDs = ids;
        [self sendJSON:@{LPS("type"): LPS("EDIT_TRACKS_INFO"), LPS("requestId"): @([self nextReqId]),
                         LPS("mediaSessionId"): @(self->_mediaSessionId),
                         LPS("activeTrackIds"): ids}
                toDest:self->_transportId ns:kCastNSMedia];
    });
}

- (void)stopMedia {
    dispatch_async(_netQueue, ^{
        if (self->_closed || !self->_transportId.length || !self->_mediaSessionId) return;
        [self sendJSON:@{LPS("type"): LPS("STOP"), LPS("requestId"): @([self nextReqId]),
                         LPS("mediaSessionId"): @(self->_mediaSessionId)}
                toDest:self->_transportId ns:kCastNSMedia];
    });
}

- (void)disconnectAndStopApp:(BOOL)stopApp {
    dispatch_async(_netQueue, ^{
        if (self->_closed) return;
        if (stopApp && self->_sessionId.length) {
            [self sendJSON:@{LPS("type"): LPS("STOP"), LPS("requestId"): @([self nextReqId]),
                             LPS("sessionId"): self->_sessionId}
                    toDest:LPS("receiver-0") ns:kCastNSReceiver];
        }
        if (self->_transportId.length) {
            [self sendJSON:@{LPS("type"): LPS("CLOSE")} toDest:self->_transportId ns:kCastNSConn];
        }
        [self sendJSON:@{LPS("type"): LPS("CLOSE")} toDest:LPS("receiver-0") ns:kCastNSConn];
        self->_closed = YES;
        self->_connected = NO;
        self->_mediaConnected = NO;
        if (self->_heartbeatTimer) { dispatch_source_cancel(self->_heartbeatTimer); self->_heartbeatTimer = nil; }
        if (self->_pollTimer) { dispatch_source_cancel(self->_pollTimer); self->_pollTimer = nil; }
        nw_connection_t c = self->_conn;
        self->_conn = nil;
        if (c) {
            // Brief flush delay so STOP/CLOSE frames reach Google TV before TCP FIN.
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)), self->_netQueue, ^{
                nw_connection_cancel(c);
            });
        }
    });
}
@end
