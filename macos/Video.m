#import "Window.h"
#import <Vision/Vision.h>
#import <CoreImage/CoreImage.h>
#import <VideoToolbox/VideoToolbox.h>
#import <AudioToolbox/AudioToolbox.h>
#import <MediaToolbox/MediaToolbox.h>
#import <MediaPlayer/MediaPlayer.h>
#import <MediaAccessibility/MediaAccessibility.h>
#import <CoreAudio/CoreAudio.h>
#import <CoreMedia/CoreMedia.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <sys/mman.h>
#import <sys/stat.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <fcntl.h>
#import <unistd.h>
#import <pthread.h>

// Dedicated OS pthread work queue so Blood std.hot handles (thread-local box storage)
// are always opened, read, seeked, and dropped on the exact same OS thread.
typedef struct LPThreadJob {
    void (^block)(void);
    struct LPThreadJob *next;
} LPThreadJob;

LP_DIRECT_MEMBERS
@interface LPDemuxThread : NSObject
- (void)sync:(void (^)(void))block;
- (void)async:(void (^)(void))block;
- (void)stop;
@end

@implementation LPDemuxThread {
    pthread_t _tid;
    pthread_mutex_t _mtx;
    pthread_cond_t _cv;
    LPThreadJob *_head, *_tail;
    BOOL _started, _stopping, _stopped;
}

static void *LPDemuxThreadEntry(void *arg) {
    LPDemuxThread *self = (__bridge LPDemuxThread *)arg;
    for (;;) {
        pthread_mutex_lock(&self->_mtx);
        while (!self->_head && !self->_stopping) {
            pthread_cond_wait(&self->_cv, &self->_mtx);
        }
        LPThreadJob *job = self->_head;
        if (job) {
            self->_head = job->next;
            if (!self->_head) self->_tail = NULL;
        }
        BOOL done = (!job && self->_stopping);
        pthread_mutex_unlock(&self->_mtx);
        if (done) break;
        if (job) {
            @autoreleasepool {
                if (job->block) job->block();
            }
            job->block = nil;
            free(job);
        }
    }
    return NULL;
}

- (instancetype)init {
    if ((self = [super init])) {
        pthread_mutex_init(&_mtx, NULL);
        pthread_cond_init(&_cv, NULL);
        _started = (pthread_create(&_tid, NULL, LPDemuxThreadEntry, (__bridge void *)self) == 0);
    }
    return self;
}

- (void)dealloc {
    [self stop];
    pthread_cond_destroy(&_cv);
    pthread_mutex_destroy(&_mtx);
}

- (void)async:(void (^)(void))block {
    if (!block || !_started) return;
    LPThreadJob *job = calloc(1, sizeof(LPThreadJob));
    job->block = [block copy];
    pthread_mutex_lock(&_mtx);
    if (_stopping) {
        pthread_mutex_unlock(&_mtx);
        job->block = nil;
        free(job);
        return;
    }
    if (_tail) _tail->next = job; else _head = job;
    _tail = job;
    pthread_cond_signal(&_cv);
    pthread_mutex_unlock(&_mtx);
}

- (void)sync:(void (^)(void))block {
    if (!block || !_started) return;
    if (pthread_equal(pthread_self(), _tid)) { block(); return; }
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    LPThreadJob *job = calloc(1, sizeof(LPThreadJob));
    job->block = [^{
        block();
        dispatch_semaphore_signal(sem);
    } copy];
    pthread_mutex_lock(&_mtx);
    if (_stopping) {
        pthread_mutex_unlock(&_mtx);
        job->block = nil;
        free(job);
        return;
    }
    if (_tail) _tail->next = job; else _head = job;
    _tail = job;
    pthread_cond_signal(&_cv);
    pthread_mutex_unlock(&_mtx);
    dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
}

- (void)stop {
    if (!_started) return;
    pthread_mutex_lock(&_mtx);
    if (_stopped) { pthread_mutex_unlock(&_mtx); return; }
    _stopping = YES;
    pthread_cond_broadcast(&_cv);
    pthread_mutex_unlock(&_mtx);
    if (!pthread_equal(pthread_self(), _tid)) {
        pthread_join(_tid, NULL);
    }
    pthread_mutex_lock(&_mtx);
    _stopped = YES;
    pthread_mutex_unlock(&_mtx);
}
@end

static inline void LPRunSync(LPDemuxThread *t, void (^b)(void)) { [t sync:b]; }
static inline void LPRunAsync(LPDemuxThread *t, void (^b)(void)) { [t async:b]; }

#pragma mark - Blood Unified Demuxer Models & Format Descriptions

LP_DIRECT_MEMBERS
@interface LPMediaTrackInfo : NSObject
@property (nonatomic) uint64_t number;
@property (nonatomic) uint8_t kind; // 1=video, 2=audio, 17=subtitle
@property (nonatomic) BOOL isDefault;
@property (nonatomic) uint32_t width, height, displayWidth, displayHeight;
@property (nonatomic) uint32_t channels, bitDepth;
@property (nonatomic) double sampleRate;
@property (nonatomic) uint64_t codecDelayNs, defaultDurationNs;
@property (nonatomic) uint32_t colorPrimaries, colorTransfer, colorMatrix, colorRange;
@property (nonatomic) NSData *codecPrivate;
@property (nonatomic) NSString *codecID, *language, *name;
- (NSString *)displayLabel;
@end

@implementation LPMediaTrackInfo
- (NSString *)displayLabel {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (_name.length) [parts addObject:_name];
    if (_language.length && ![_language isEqualToString:LPS("und")]) [parts addObject:_language.uppercaseString];
    if (_codecID.length) {
        NSString *shortCodec = _codecID;
        if ([shortCodec hasPrefix:LPS("V_")] || [shortCodec hasPrefix:LPS("A_")] || [shortCodec hasPrefix:LPS("S_")])
            shortCodec = [shortCodec substringFromIndex:2];
        [parts addObject:shortCodec];
    }
    if (!parts.count) return [NSString stringWithFormat:@"Track %llu", _number];
    return [parts componentsJoinedByString:@" · "];
}
@end

LP_DIRECT_MEMBERS
@interface LPChapter : NSObject
@property (nonatomic) double startSec;
@property (nonatomic) NSString *title;
@end
@implementation LPChapter
@end

LP_DIRECT_MEMBERS
@interface LPSubCue : NSObject
@property (nonatomic) int64_t startMs;
@property (nonatomic) int64_t endMs;
@property (nonatomic) NSString *text;
@end
@implementation LPSubCue
@end

static void RegisterSupplementalDecoders(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9);
        VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_AV1);
    });
}

static NSString *ReadLPStr(const uint8_t *buf, size_t len, size_t *pos) {
    if (*pos + 4 > len) return @"";
    uint32_t n = 0;
    memcpy(&n, buf + *pos, 4);
    *pos += 4;
    if (*pos + n > len) return @"";
    NSString *s = [[NSString alloc] initWithBytes:buf + *pos length:n encoding:NSUTF8StringEncoding] ?: @"";
    *pos += n;
    return s;
}

static NSArray<LPMediaTrackInfo *> *ReadMediaInfo(uint64_t handle, const uint8_t *fileBytes, size_t fileLen,
                                                  int64_t *outDurNs, NSArray<LPChapter *> **outChapters) {
    size_t cap = 8192;
    uint8_t *buf = malloc(cap);
    uint64_t need = redroom_media_info(handle, fileBytes, fileLen, buf, cap);
    if (need > cap) {
        buf = realloc(buf, (size_t)need);
        need = redroom_media_info(handle, fileBytes, fileLen, buf, (size_t)need);
    }
    NSMutableArray<LPMediaTrackInfo *> *tracks = [NSMutableArray array];
    NSMutableArray<LPChapter *> *chapters = [NSMutableArray array];
    if (need < 16) { free(buf); if (outChapters) *outChapters = chapters; return tracks; }

    int64_t durNs = 0;
    uint32_t trackCount = 0, chapCount = 0;
    memcpy(&durNs, buf, 8);
    memcpy(&trackCount, buf + 8, 4);
    memcpy(&chapCount, buf + 12, 4);
    if (outDurNs) *outDurNs = durNs;
    size_t pos = 16;

    for (uint32_t i = 0; i < trackCount && pos + 80 <= need; i++) {
        LPMediaTrackInfo *t = [LPMediaTrackInfo new];
        uint64_t num, srBits, cdelay, ddur;
        uint32_t w, h, dw, dh, ch, bd, cp, ct, cm, cr, cplen;
        memcpy(&num, buf + pos, 8); pos += 8;
        t.number = num;
        t.kind = buf[pos++];
        t.isDefault = buf[pos++] != 0;
        pos += 2;
        memcpy(&w, buf + pos, 4); pos += 4;
        memcpy(&h, buf + pos, 4); pos += 4;
        memcpy(&dw, buf + pos, 4); pos += 4;
        memcpy(&dh, buf + pos, 4); pos += 4;
        memcpy(&ch, buf + pos, 4); pos += 4;
        memcpy(&bd, buf + pos, 4); pos += 4;
        memcpy(&srBits, buf + pos, 8); pos += 8;
        memcpy(&cdelay, buf + pos, 8); pos += 8;
        memcpy(&ddur, buf + pos, 8); pos += 8;
        memcpy(&cp, buf + pos, 4); pos += 4;
        memcpy(&ct, buf + pos, 4); pos += 4;
        memcpy(&cm, buf + pos, 4); pos += 4;
        memcpy(&cr, buf + pos, 4); pos += 4;
        memcpy(&cplen, buf + pos, 4); pos += 4;
        if (pos + cplen <= need && cplen > 0) {
            t.codecPrivate = [NSData dataWithBytes:buf + pos length:cplen];
            pos += cplen;
        }
        double sr = 0;
        memcpy(&sr, &srBits, 8);
        t.width = w; t.height = h; t.displayWidth = dw; t.displayHeight = dh;
        t.channels = ch; t.bitDepth = bd; t.sampleRate = sr;
        t.codecDelayNs = cdelay; t.defaultDurationNs = ddur;
        t.colorPrimaries = cp; t.colorTransfer = ct; t.colorMatrix = cm; t.colorRange = cr;
        t.codecID = ReadLPStr(buf, (size_t)need, &pos);
        t.language = ReadLPStr(buf, (size_t)need, &pos);
        t.name = ReadLPStr(buf, (size_t)need, &pos);
        [tracks addObject:t];
    }
    for (uint32_t i = 0; i < chapCount && pos + 12 <= need; i++) {
        int64_t startNs = 0;
        memcpy(&startNs, buf + pos, 8); pos += 8;
        NSString *title = ReadLPStr(buf, (size_t)need, &pos);
        LPChapter *c = [LPChapter new];
        c.startSec = (double)startNs / 1e9;
        c.title = title.length ? title : [NSString stringWithFormat:@"Chapter %u", i + 1];
        [chapters addObject:c];
    }
    free(buf);
    if (outChapters) *outChapters = chapters;
    return tracks;
}

static NSData *BuildVPCCAtom(LPMediaTrackInfo *t, const uint8_t *firstFrame, size_t firstLen) {
    uint8_t profile = 0, level = 10, bitDepth = 8, chroma = 1;
    const uint8_t *priv = t.codecPrivate.bytes;
    size_t privLen = t.codecPrivate.length;
    size_t p = 0;
    while (p + 2 <= privLen) {
        uint8_t fid = priv[p], flen = priv[p + 1];
        if (p + 2 + flen > privLen) break;
        if (flen == 1) {
            uint8_t v = priv[p + 2];
            if (fid == 1) profile = v;
            else if (fid == 2) level = v;
            else if (fid == 3) bitDepth = v;
            else if (fid == 4) chroma = v;
        }
        p += 2 + flen;
    }
    if (!privLen && firstFrame && firstLen >= 1 && (firstFrame[0] >> 6) == 2) {
        uint8_t b0 = firstFrame[0];
        profile = (uint8_t)(((b0 >> 5) & 1) | (((b0 >> 4) & 1) << 1));
        if (profile == 2) bitDepth = 10;
        else if (profile == 1 || profile == 3) chroma = 3;
    }
    uint8_t fullRange = (t.colorRange == 2) ? 1 : 0;
    uint8_t primaries = t.colorPrimaries ? (uint8_t)t.colorPrimaries : 1;
    uint8_t transfer = t.colorTransfer ? (uint8_t)t.colorTransfer : 1;
    uint8_t matrix = t.colorMatrix ? (uint8_t)t.colorMatrix : 1;
    uint8_t vpcc[12] = {
        1, 0, 0, 0, profile, level,
        (uint8_t)(((bitDepth & 0xF) << 4) | ((chroma & 0x7) << 1) | fullRange),
        primaries, transfer, matrix, 0, 0
    };
    return [NSData dataWithBytes:vpcc length:sizeof(vpcc)];
}

static CMVideoFormatDescriptionRef CreateH264FormatFromAVCC(NSData *avcc) {
    const uint8_t *b = avcc.bytes;
    size_t len = avcc.length;
    if (!b || len < 7) return NULL;
    int nalLenSize = (b[4] & 0x03) + 1;
    uint8_t numSPS = b[5] & 0x1F;
    size_t p = 6;
    const uint8_t *ptrs[32];
    size_t sizes[32];
    size_t count = 0;
    for (uint8_t i = 0; i < numSPS && p + 2 <= len; i++) {
        size_t n = ((size_t)b[p] << 8) | b[p + 1]; p += 2;
        if (p + n > len) return NULL;
        if (n > 0 && count < 32) { ptrs[count] = b + p; sizes[count] = n; count++; }
        p += n;
    }
    if (p >= len) return NULL;
    uint8_t numPPS = b[p++];
    for (uint8_t i = 0; i < numPPS && p + 2 <= len; i++) {
        size_t n = ((size_t)b[p] << 8) | b[p + 1]; p += 2;
        if (p + n > len) return NULL;
        if (n > 0 && count < 32) { ptrs[count] = b + p; sizes[count] = n; count++; }
        p += n;
    }
    if (count < 2) return NULL;
    CMVideoFormatDescriptionRef fmt = NULL;
    OSStatus st = CMVideoFormatDescriptionCreateFromH264ParameterSets(
        kCFAllocatorDefault, count, ptrs, sizes, nalLenSize, &fmt);
    return (st == noErr) ? fmt : NULL;
}

static CMVideoFormatDescriptionRef CreateHEVCFormatFromHVCC(NSData *hvcc) {
    const uint8_t *b = hvcc.bytes;
    size_t len = hvcc.length;
    if (!b || len < 23) return NULL;
    int nalLenSize = (b[21] & 0x03) + 1;
    uint8_t numArrays = b[22];
    size_t p = 23;
    const uint8_t *ptrs[32];
    size_t sizes[32];
    size_t count = 0;
    for (uint8_t a = 0; a < numArrays && p + 3 <= len; a++) {
        p++; // array_completeness + NAL_unit_type
        uint16_t numNalus = (uint16_t)((b[p] << 8) | b[p + 1]); p += 2;
        for (uint16_t i = 0; i < numNalus && p + 2 <= len; i++) {
            size_t n = ((size_t)b[p] << 8) | b[p + 1]; p += 2;
            if (p + n > len) return NULL;
            if (n > 0 && count < 32) { ptrs[count] = b + p; sizes[count] = n; count++; }
            p += n;
        }
    }
    if (count < 3) return NULL;
    CMVideoFormatDescriptionRef fmt = NULL;
    OSStatus st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
        kCFAllocatorDefault, count, ptrs, sizes, nalLenSize, NULL, &fmt);
    return (st == noErr) ? fmt : NULL;
}

static CMVideoFormatDescriptionRef CreateVideoFormat(LPMediaTrackInfo *t, const uint8_t *firstFrame, size_t firstLen) {
    RegisterSupplementalDecoders();
    CMVideoCodecType ctype = 0;
    NSString *atomKey = nil;
    NSData *atomData = nil;
    NSData *priv = t.codecPrivate;
    BOOL hasColorExt = (t.colorPrimaries || t.colorTransfer || t.colorMatrix || t.colorRange);

    CMVideoFormatDescriptionRef psFmt = NULL;
    if ([t.codecID isEqualToString:LPS("V_MPEG4/ISO/AVC")]) {
        if (priv.length >= 7) psFmt = CreateH264FormatFromAVCC(priv);
        if (psFmt && !hasColorExt) return psFmt;
        ctype = kCMVideoCodecType_H264;
        atomKey = LPS("avcC");
        atomData = priv;
    } else if ([t.codecID isEqualToString:LPS("V_MPEGH/ISO/HEVC")]) {
        if (priv.length >= 23) psFmt = CreateHEVCFormatFromHVCC(priv);
        if (psFmt && !hasColorExt) return psFmt;
        ctype = kCMVideoCodecType_HEVC;
        atomKey = LPS("hvcC");
        atomData = priv;
    } else if ([t.codecID isEqualToString:LPS("V_VP9")]) {
        ctype = kCMVideoCodecType_VP9;
        atomKey = LPS("vpcC");
        atomData = BuildVPCCAtom(t, firstFrame, firstLen);
    } else if ([t.codecID isEqualToString:LPS("V_AV1")]) {
        ctype = kCMVideoCodecType_AV1;
        atomKey = LPS("av1C");
        atomData = priv;
    } else if ([t.codecID isEqualToString:LPS("V_MPEG2")]) {
        ctype = kCMVideoCodecType_MPEG2Video;
    } else if ([t.codecID isEqualToString:LPS("V_MJPEG")]) {
        ctype = kCMVideoCodecType_JPEG;
    } else if ([t.codecID isEqualToString:LPS("V_PRORES")]) {
        const uint8_t *b = priv.bytes;
        ctype = (priv.length >= 4) ? ((CMVideoCodecType)b[0] << 24 | (CMVideoCodecType)b[1] << 16 |
                                      (CMVideoCodecType)b[2] << 8 | (CMVideoCodecType)b[3])
                                   : kCMVideoCodecType_AppleProRes422;
    } else {
        return NULL;
    }

    // Preserve SPS/VUI HDR color tags (e.g. PQ/HLG) parsed by VideoToolbox while overlaying MKV Colour tags.
    NSMutableDictionary *ext = psFmt
        ? ([(__bridge NSDictionary *)CMFormatDescriptionGetExtensions(psFmt) mutableCopy] ?: [NSMutableDictionary dictionary])
        : [NSMutableDictionary dictionary];
    int32_t w = t.width ? (int32_t)t.width : 1280;
    int32_t h = t.height ? (int32_t)t.height : 720;
    if (psFmt) {
        CMVideoDimensions d = CMVideoFormatDescriptionGetDimensions(psFmt);
        if (d.width > 0 && d.height > 0) { w = d.width; h = d.height; }
        CFRelease(psFmt);
    } else if (atomKey && atomData.length) {
        ext[(__bridge id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = @{atomKey: atomData};
    }
    if (t.colorPrimaries == 9)
        ext[(__bridge id)kCMFormatDescriptionExtension_ColorPrimaries] = (__bridge id)kCMFormatDescriptionColorPrimaries_ITU_R_2020;
    else if (t.colorPrimaries == 1)
        ext[(__bridge id)kCMFormatDescriptionExtension_ColorPrimaries] = (__bridge id)kCMFormatDescriptionColorPrimaries_ITU_R_709_2;
    if (t.colorTransfer == 16)
        ext[(__bridge id)kCMFormatDescriptionExtension_TransferFunction] = (__bridge id)kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ;
    else if (t.colorTransfer == 18)
        ext[(__bridge id)kCMFormatDescriptionExtension_TransferFunction] = (__bridge id)kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG;
    else if (t.colorTransfer == 1)
        ext[(__bridge id)kCMFormatDescriptionExtension_TransferFunction] = (__bridge id)kCMFormatDescriptionTransferFunction_ITU_R_709_2;
    if (t.colorMatrix == 9)
        ext[(__bridge id)kCMFormatDescriptionExtension_YCbCrMatrix] = (__bridge id)kCMFormatDescriptionYCbCrMatrix_ITU_R_2020;
    else if (t.colorMatrix == 1)
        ext[(__bridge id)kCMFormatDescriptionExtension_YCbCrMatrix] = (__bridge id)kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2;
    if (t.colorRange == 2)
        ext[(__bridge id)kCMFormatDescriptionExtension_FullRangeVideo] = @YES;

    CMVideoFormatDescriptionRef fmt = NULL;
    OSStatus st = CMVideoFormatDescriptionCreate(kCFAllocatorDefault, ctype, w, h,
                                                 (__bridge CFDictionaryRef)ext, &fmt);
    return (st == noErr) ? fmt : NULL;
}

static NSData *BuildESDSFromASC(const uint8_t *asc, size_t ascLen) {
    if (!asc || !ascLen || ascLen > 120) return nil;
    NSMutableData *d = [NSMutableData dataWithCapacity:ascLen + 32];
    uint8_t dsiLen = (uint8_t)ascLen;
    uint8_t dcLen = (uint8_t)(13 + 2 + dsiLen);
    uint8_t esLen = (uint8_t)(3 + 2 + dcLen + 3);
    uint8_t head[] = {
        0x03, esLen, 0x00, 0x01, 0x00,
        0x04, dcLen, 0x40, 0x15, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x05, dsiLen
    };
    [d appendBytes:head length:sizeof(head)];
    [d appendBytes:asc length:ascLen];
    uint8_t tail[] = { 0x06, 0x01, 0x02 };
    [d appendBytes:tail length:sizeof(tail)];
    return d;
}

static CMAudioFormatDescriptionRef CreateAudioFormat(LPMediaTrackInfo *t) {
    AudioStreamBasicDescription asbd;
    memset(&asbd, 0, sizeof(asbd));
    asbd.mSampleRate = t.sampleRate > 0 ? t.sampleRate : 48000.0;
    asbd.mChannelsPerFrame = t.channels ? t.channels : 2;
    NSData *priv = t.codecPrivate;
    NSData *cookie = nil;

    if ([t.codecID isEqualToString:LPS("A_OPUS")]) {
        asbd.mFormatID = kAudioFormatOpus;
        asbd.mSampleRate = 48000.0;
        asbd.mFramesPerPacket = 960;
    } else if ([t.codecID isEqualToString:LPS("A_VORBIS")]) {
        asbd.mFormatID = 0x766F7262; // 'vorb' (AudioToolbox built-in Vorbis decoder)
        cookie = priv;
    } else if ([t.codecID isEqualToString:LPS("A_AAC")] || [t.codecID hasPrefix:LPS("A_AAC/")]) {
        asbd.mFormatID = kAudioFormatMPEG4AAC;
        BOOL isSBR = [t.codecID containsString:LPS("SBR")];
        if (!isSBR && priv.length >= 2) {
            uint8_t objType = (((const uint8_t *)priv.bytes)[0] >> 3) & 0x1F;
            if (objType == 5 || objType == 29) isSBR = YES;
        }
        asbd.mFramesPerPacket = isSBR ? 2048 : 1024;
        if (priv.length) cookie = BuildESDSFromASC(priv.bytes, priv.length);
    } else if ([t.codecID isEqualToString:LPS("A_FLAC")]) {
        asbd.mFormatID = kAudioFormatFLAC;
        if (priv.length > 4 && memcmp(priv.bytes, "fLaC", 4) == 0)
            cookie = [NSData dataWithBytes:(const uint8_t *)priv.bytes + 4 length:priv.length - 4];
        else if (priv.length)
            cookie = priv;
        UInt32 bps = t.bitDepth ?: 16;
        UInt32 fpp = 4096;
        if (cookie.length >= 18) {
            const uint8_t *si = (const uint8_t *)cookie.bytes + 4; // skip 4-byte metadata block header
            uint16_t maxBlk = ((uint16_t)si[2] << 8) | si[3];
            if (maxBlk > 0) fpp = maxBlk;
            uint32_t sbps = (((uint32_t)(si[12] & 1) << 4) | (si[13] >> 4)) + 1;
            if (sbps >= 8 && sbps <= 32) bps = sbps;
        }
        asbd.mFramesPerPacket = fpp;
        asbd.mFormatFlags = (bps <= 16) ? kAppleLosslessFormatFlag_16BitSourceData
            : (bps <= 20 ? kAppleLosslessFormatFlag_20BitSourceData
            : (bps <= 24 ? kAppleLosslessFormatFlag_24BitSourceData : kAppleLosslessFormatFlag_32BitSourceData));
    } else if ([t.codecID isEqualToString:LPS("A_MPEG/L3")]) {
        asbd.mFormatID = kAudioFormatMPEGLayer3;
        asbd.mFramesPerPacket = 1152;
    } else if ([t.codecID isEqualToString:LPS("A_AC3")]) {
        asbd.mFormatID = kAudioFormatAC3;
        asbd.mFramesPerPacket = 1536;
    } else if ([t.codecID isEqualToString:LPS("A_EAC3")]) {
        asbd.mFormatID = kAudioFormatEnhancedAC3;
        asbd.mFramesPerPacket = 1536;
    } else if ([t.codecID isEqualToString:LPS("A_ALAC")]) {
        asbd.mFormatID = kAudioFormatAppleLossless;
        cookie = priv;
    } else if ([t.codecID hasPrefix:LPS("A_PCM/")]) {
        asbd.mFormatID = kAudioFormatLinearPCM;
        UInt32 bits = t.bitDepth ? t.bitDepth : 16;
        asbd.mBitsPerChannel = bits;
        asbd.mBytesPerFrame = (bits / 8) * asbd.mChannelsPerFrame;
        asbd.mFramesPerPacket = 1;
        asbd.mBytesPerPacket = asbd.mBytesPerFrame;
        if ([t.codecID containsString:LPS("FLOAT")]) asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
        else if ([t.codecID containsString:LPS("BIG")]) asbd.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsPacked;
        else asbd.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked;
    } else {
        return NULL;
    }

    CMAudioFormatDescriptionRef fmt = NULL;
    OSStatus st = CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &asbd, 0, NULL,
                                                 cookie.length, cookie.bytes, NULL, &fmt);
    return (st == noErr) ? fmt : NULL;
}

static NSArray<LPSubCue *> *ParseSubtitlesFromData(NSData *data) {
    if (!data.length) return @[];
    size_t cap = MAX((size_t)4096, data.length * 2 + 16);
    uint8_t *buf = malloc(cap);
    uint64_t need = redroom_parse_subtitles(data.bytes, data.length, buf, cap);
    if (need > cap) {
        buf = realloc(buf, (size_t)need);
        need = redroom_parse_subtitles(data.bytes, data.length, buf, (size_t)need);
    }
    NSMutableArray<LPSubCue *> *out = [NSMutableArray array];
    if (need < 4) { free(buf); return out; }
    uint32_t count = 0;
    memcpy(&count, buf, 4);
    size_t pos = 4;
    for (uint32_t i = 0; i < count && pos + 20 <= need; i++) {
        int64_t s = 0, e = 0;
        memcpy(&s, buf + pos, 8); pos += 8;
        memcpy(&e, buf + pos, 8); pos += 8;
        NSString *txt = ReadLPStr(buf, (size_t)need, &pos);
        if (txt.length) {
            LPSubCue *c = [LPSubCue new];
            c.startMs = s; c.endMs = e; c.text = txt;
            [out addObject:c];
        }
    }
    free(buf);
    return out;
}

static NSString *CleanSubtitleBytes(const uint8_t *raw, size_t len, BOOL isAss) {
    if (!raw || !len) return @"";
    size_t cap = len + 16;
    uint8_t *buf = malloc(cap);
    uint64_t n = redroom_clean_subtitle(raw, len, isAss, buf, cap);
    if (n > cap) {
        buf = realloc(buf, (size_t)n);
        n = redroom_clean_subtitle(raw, len, isAss, buf, (size_t)n);
    }
    NSString *s = n ? [[NSString alloc] initWithBytes:buf length:(size_t)n encoding:NSUTF8StringEncoding] : @"";
    free(buf);
    return s ?: @"";
}

#pragma mark - 200% Volume Boost Audio Tap (AVPlayer)

typedef struct {
    _Atomic float gain;
} LPBoostCtx;

static void BoostTapInit(MTAudioProcessingTapRef tap, void *clientInfo, void **tapStorageOut) {
    *tapStorageOut = clientInfo;
}
static void BoostTapFinalize(MTAudioProcessingTapRef tap) {
    LPBoostCtx *ctx = (LPBoostCtx *)MTAudioProcessingTapGetStorage(tap);
    if (ctx) free(ctx);
}
static void BoostTapProcess(MTAudioProcessingTapRef tap, CMItemCount numberFrames,
                            MTAudioProcessingTapFlags flags, AudioBufferList *bufferListInOut,
                            CMItemCount *numberFramesOut, MTAudioProcessingTapFlags *flagsOut) {
    OSStatus st = MTAudioProcessingTapGetSourceAudio(tap, numberFrames, bufferListInOut, flagsOut, NULL, numberFramesOut);
    if (st != noErr) return;
    LPBoostCtx *ctx = (LPBoostCtx *)MTAudioProcessingTapGetStorage(tap);
    float gain = ctx ? atomic_load(&ctx->gain) : 1.0f;
    if (gain <= 1.01f) return;
    for (UInt32 b = 0; b < bufferListInOut->mNumberBuffers; b++) {
        float *samples = (float *)bufferListInOut->mBuffers[b].mData;
        UInt32 count = bufferListInOut->mBuffers[b].mDataByteSize / sizeof(float);
        for (UInt32 i = 0; i < count; i++) {
            float v = samples[i] * gain;
            if (v > 0.85f) v = 0.85f + 0.15f * tanhf((v - 0.85f) / 0.15f);
            else if (v < -0.85f) v = -0.85f + 0.15f * tanhf((v + 0.85f) / 0.15f);
            samples[i] = v;
        }
    }
}

#pragma mark - Hardware Thumbnails, Audio Artwork & Metadata Probes

static BOOL MMapFile(NSString *path, int *outFd, const uint8_t **outBytes, size_t *outLen) {
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return NO;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size <= 0) { close(fd); return NO; }
    void *ptr = mmap(NULL, (size_t)st.st_size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (ptr == MAP_FAILED) { close(fd); return NO; }
    madvise(ptr, (size_t)st.st_size, MADV_SEQUENTIAL);
    *outFd = fd; *outBytes = (const uint8_t *)ptr; *outLen = (size_t)st.st_size;
    return YES;
}

static NSImage *RenderAudioGlyphImage(NSString *ext) {
    return [NSImage imageWithSize:NSMakeSize(240, 240) flipped:NO drawingHandler:^BOOL(NSRect r) {
        [[NSColor colorWithRed:0.14 green:0.08 blue:0.10 alpha:1] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:r xRadius:24 yRadius:24] fill];
        NSImage *sym = [LPSymbol(LPS("waveform")) imageWithSymbolConfiguration:
                        [NSImageSymbolConfiguration configurationWithPointSize:76 weight:NSFontWeightLight]];
        if (sym) {
            [sym drawInRect:NSMakeRect(66, 92, 108, 86) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:0.9];
        }
        NSString *badge = ext.length ? ext.uppercaseString : LPS("AUDIO");
        NSDictionary *attrs = @{
            NSFontAttributeName: [NSFont monospacedSystemFontOfSize:18 weight:NSFontWeightBold],
            NSForegroundColorAttributeName: [NSColor colorWithRed:1.0 green:0.42 blue:0.44 alpha:0.92],
        };
        NSSize ts = [badge sizeWithAttributes:attrs];
        [badge drawAtPoint:NSMakePoint(floor((240 - ts.width) / 2), 36) withAttributes:attrs];
        return YES;
    }];
}

// Extracts embedded cover art from a FLAC METADATA_BLOCK_PICTURE (type 6) directly off disk.
static NSImage *ExtractFLACCoverArt(NSString *path) {
    if (![path.pathExtension.lowercaseString isEqualToString:LPS("flac")]) return nil;
    int fd = -1; const uint8_t *b = NULL; size_t len = 0;
    if (!MMapFile(path, &fd, &b, &len)) return nil;
    NSImage *art = nil;
    if (len >= 8 && memcmp(b, "fLaC", 4) == 0) {
        size_t pos = 4;
        while (pos + 4 <= len) {
            uint8_t hdr = b[pos];
            BOOL isLast = (hdr & 0x80) != 0;
            uint8_t btype = hdr & 0x7F;
            uint32_t blen = ((uint32_t)b[pos + 1] << 16) | ((uint32_t)b[pos + 2] << 8) | b[pos + 3];
            pos += 4;
            if (pos + blen > len) break;
            if (btype == 6 && blen >= 32) {
                size_t p = pos + 4; // skip picture type
                if (p + 4 <= pos + blen) {
                    uint32_t mimeLen = ((uint32_t)b[p] << 24) | ((uint32_t)b[p+1] << 16) | ((uint32_t)b[p+2] << 8) | b[p+3];
                    p += 4 + mimeLen;
                    if (p + 4 <= pos + blen) {
                        uint32_t descLen = ((uint32_t)b[p] << 24) | ((uint32_t)b[p+1] << 16) | ((uint32_t)b[p+2] << 8) | b[p+3];
                        p += 4 + descLen + 16; // skip w, h, depth, indexed colors
                        if (p + 4 <= pos + blen) {
                            uint32_t imgLen = ((uint32_t)b[p] << 24) | ((uint32_t)b[p+1] << 16) | ((uint32_t)b[p+2] << 8) | b[p+3];
                            p += 4;
                            if (imgLen > 16 && p + imgLen <= pos + blen) {
                                NSImage *cand = [[NSImage alloc] initWithData:[NSData dataWithBytes:b + p length:imgLen]];
                                if (cand.isValid) { art = cand; break; }
                            }
                        }
                    }
                }
            }
            pos += blen;
            if (isLast) break;
        }
    }
    munmap((void *)b, len);
    close(fd);
    return art;
}

static NSImage *RenderAmbientArtworkBackdrop(NSImage *art) {
    if (!art.isValid) return nil;
    CGImageRef cg = [art CGImageForProposedRect:NULL context:nil hints:nil];
    if (!cg) return nil;
    CIImage *ci = [CIImage imageWithCGImage:cg];
    CGFloat sw = ci.extent.size.width, sh = ci.extent.size.height;
    if (sw < 2 || sh < 2) return nil;
    CGFloat scale = 180.0 / MAX(sw, sh);
    ci = [ci imageByApplyingTransform:CGAffineTransformMakeScale(scale, scale)];
    CGRect crop = ci.extent;
    CIFilter *sat = [CIFilter filterWithName:LPS("CIColorControls")];
    [sat setValue:ci forKey:kCIInputImageKey];
    [sat setValue:@1.42 forKey:kCIInputSaturationKey];
    [sat setValue:@(-0.08) forKey:kCIInputBrightnessKey];
    CIFilter *blur = [CIFilter filterWithName:LPS("CIGaussianBlur")];
    [blur setValue:[sat.outputImage imageByClampingToExtent] forKey:kCIInputImageKey];
    [blur setValue:@22.0 forKey:kCIInputRadiusKey];
    CIImage *out = [blur.outputImage imageByCroppingToRect:crop];
    if (!out) return nil;
    static CIContext *ctx;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ ctx = [CIContext contextWithOptions:@{kCIContextUseSoftwareRenderer: @NO}]; });
    CGImageRef outCG = [ctx createCGImage:out fromRect:crop];
    if (!outCG) return nil;
    NSImage *res = [[NSImage alloc] initWithCGImage:outCG size:NSMakeSize(crop.size.width, crop.size.height)];
    CGImageRelease(outCG);
    return res;
}

LPImage *LPDecodeAudioThumb(NSString *path) {
    LPImage *res = [LPImage new];
    res.isVideo = YES; // triggers duration pill in sidebar & grid
    NSURL *url = [NSURL fileURLWithPath:path];
    if (!LPIsDemuxedPath(path)) {
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:url options:nil];
        double d = CMTimeGetSeconds(asset.duration);
        res.duration = isfinite(d) && d > 0 ? d : 0;
        for (AVMetadataItem *item in asset.commonMetadata) {
            if ([item.commonKey isEqualToString:AVMetadataCommonKeyArtwork] && item.dataValue.length) {
                NSImage *art = [[NSImage alloc] initWithData:item.dataValue];
                if (art.isValid) { res.image = art; res.pixels = art.size; return res; }
            }
        }
        NSImage *flacArt = ExtractFLACCoverArt(path);
        if (flacArt) { res.image = flacArt; res.pixels = flacArt.size; return res; }
    } else {
        double dur = 0;
        LPMKVProbeDimensions(path, NULL, NULL, &dur, NULL);
        res.duration = dur;
    }
    res.image = RenderAudioGlyphImage(path.pathExtension);
    res.pixels = NSMakeSize(240, 240);
    return res;
}

BOOL LPMKVProbeDimensions(NSString *path, NSUInteger *outW, NSUInteger *outH, double *outDuration, NSString **outCodec) {
    int fd = -1; const uint8_t *bytes = NULL; size_t len = 0;
    if (!MMapFile(path, &fd, &bytes, &len)) return NO;
    uint64_t h = redroom_media_open(bytes, len);
    BOOL ok = NO;
    if (h) {
        int64_t durNs = 0;
        NSArray<LPMediaTrackInfo *> *tracks = ReadMediaInfo(h, bytes, len, &durNs, NULL);
        for (LPMediaTrackInfo *t in tracks) {
            if (t.kind == 1) {
                NSUInteger w = t.displayWidth ?: t.width;
                NSUInteger h = t.displayHeight ?: t.height;
                if ((!w || !h) && t.codecPrivate.length) {
                    CMVideoFormatDescriptionRef fmt = CreateVideoFormat(t, NULL, 0);
                    if (fmt) {
                        CMVideoDimensions dim = CMVideoFormatDescriptionGetDimensions(fmt);
                        if (!w && dim.width > 0) w = (NSUInteger)dim.width;
                        if (!h && dim.height > 0) h = (NSUInteger)dim.height;
                        CFRelease(fmt);
                    }
                }
                if (outW) *outW = w;
                if (outH) *outH = h;
                if (outCodec) *outCodec = t.codecID;
                ok = YES;
                break;
            }
        }
        if (!ok && tracks.count) {
            LPMediaTrackInfo *a = tracks[0];
            if (outCodec) *outCodec = a.codecID;
            ok = YES;
        }
        if (outDuration) *outDuration = durNs > 0 ? (double)durNs / 1e9 : 0.0;
        redroom_media_drop(h);
    }
    munmap((void *)bytes, len);
    close(fd);
    return ok;
}

typedef struct { CGImageRef image; } LPThumbCtx;

static void ThumbDecodeCallback(void *refCon, void *frameRefCon, OSStatus status,
                                VTDecodeInfoFlags flags, CVImageBufferRef imageBuffer,
                                CMTime pts, CMTime dur) {
    LPThumbCtx *ctx = (LPThumbCtx *)refCon;
    if (status == noErr && imageBuffer && !ctx->image) {
        VTCreateCGImageFromCVPixelBuffer(imageBuffer, NULL, &ctx->image);
    }
}

static const uint8_t *PacketPtr(const LPMkvPacket *pkt, const uint8_t *fileBytes, size_t fileLen, const uint8_t *scratch, size_t scratchLen) {
    if (pkt->offset > 0) return (pkt->offset + pkt->length <= fileLen) ? (fileBytes + pkt->offset) : NULL;
    return (pkt->length <= scratchLen) ? scratch : NULL;
}

LPImage *LPDecodeMKVThumb(NSString *path) {
    if (LPIsAudioPath(path)) return LPDecodeAudioThumb(path);
    int fd = -1; const uint8_t *bytes = NULL; size_t len = 0;
    if (!MMapFile(path, &fd, &bytes, &len)) return nil;
    uint64_t handle = redroom_media_open(bytes, len);
    LPImage *res = nil;
    if (handle) {
        int64_t durNs = 0;
        NSArray<LPMediaTrackInfo *> *tracks = ReadMediaInfo(handle, bytes, len, &durNs, NULL);
        LPMediaTrackInfo *vTrack = nil;
        for (LPMediaTrackInfo *t in tracks) if (t.kind == 1) { vTrack = t; break; }
        if (!vTrack) {
            redroom_media_drop(handle);
            munmap((void *)bytes, len);
            close(fd);
            return LPDecodeAudioThumb(path);
        }
        size_t scratchCap = 2 * 1024 * 1024;
        uint8_t *scratch = malloc(scratchCap);
        const uint8_t *firstFrame = NULL;
        size_t firstLen = 0;
        NSData *vp9Copy = nil;
        if ([vTrack.codecID isEqualToString:LPS("V_VP9")] && !vTrack.codecPrivate.length) {
            LPMkvPacket peek;
            while (redroom_media_next(handle, bytes, len, &peek, scratch, scratchCap)) {
                const uint8_t *p = PacketPtr(&peek, bytes, len, scratch, scratchCap);
                if (peek.track_num == vTrack.number && peek.length && p) {
                    vp9Copy = [NSData dataWithBytes:p length:MIN((size_t)16, (size_t)peek.length)];
                    firstFrame = vp9Copy.bytes; firstLen = vp9Copy.length;
                    break;
                }
            }
            redroom_media_seek(handle, bytes, len, 0);
        }
        if ([vTrack.codecID isEqualToString:LPS("V_MJPEG")]) {
            LPMkvPacket pkt;
            while (redroom_media_next(handle, bytes, len, &pkt, scratch, scratchCap)) {
                const uint8_t *p = PacketPtr(&pkt, bytes, len, scratch, scratchCap);
                if (pkt.track_num != vTrack.number || !pkt.length || !p) continue;
                CFDataRef jd = CFDataCreate(kCFAllocatorDefault, p, (CFIndex)pkt.length);
                CGImageSourceRef src = jd ? CGImageSourceCreateWithData(jd, NULL) : NULL;
                CGImageRef cg = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
                if (src) CFRelease(src);
                if (jd) CFRelease(jd);
                if (cg) {
                    res = [LPImage new];
                    NSSize px = NSMakeSize(CGImageGetWidth(cg), CGImageGetHeight(cg));
                    res.image = [[NSImage alloc] initWithCGImage:cg size:px];
                    res.pixels = px;
                    res.isVideo = YES;
                    res.duration = durNs > 0 ? (double)durNs / 1e9 : 0.0;
                    CGImageRelease(cg);
                    break;
                }
            }
            free(scratch);
            redroom_media_drop(handle);
            munmap((void *)bytes, len);
            close(fd);
            return res;
        }
        CMVideoFormatDescriptionRef fmt = CreateVideoFormat(vTrack, firstFrame, firstLen);
        if (fmt) {
            LPThumbCtx ctx = { NULL };
            VTDecompressionOutputCallbackRecord cb = { ThumbDecodeCallback, &ctx };
            VTDecompressionSessionRef sess = NULL;
            if (VTDecompressionSessionCreate(kCFAllocatorDefault, fmt, NULL, NULL, &cb, &sess) == noErr && sess) {
                LPMkvPacket pkt;
                int tries = 0;
                while (tries < 90 && !ctx.image && redroom_media_next(handle, bytes, len, &pkt, scratch, scratchCap)) {
                    const uint8_t *p = PacketPtr(&pkt, bytes, len, scratch, scratchCap);
                    if (pkt.track_num != vTrack.number || !pkt.length || !p) continue;
                    if (tries == 0 && !(pkt.flags & 1)) continue;
                    tries++;
                    CMBlockBufferRef bb = NULL;
                    if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, (size_t)pkt.length,
                            kCFAllocatorDefault, NULL, 0, (size_t)pkt.length, 0, &bb) == noErr && bb) {
                        CMBlockBufferReplaceDataBytes(p, bb, 0, (size_t)pkt.length);
                        CMSampleTimingInfo ti = {
                            .duration = kCMTimeInvalid,
                            .presentationTimeStamp = CMTimeMake(pkt.pts_ns, 1000000000),
                            .decodeTimeStamp = kCMTimeInvalid,
                        };
                        size_t sz = (size_t)pkt.length;
                        CMSampleBufferRef sb = NULL;
                        if (CMSampleBufferCreateReady(kCFAllocatorDefault, bb, fmt, 1, 1, &ti, 1, &sz, &sb) == noErr && sb) {
                            VTDecompressionSessionDecodeFrame(sess, sb, 0, NULL, NULL);
                            VTDecompressionSessionWaitForAsynchronousFrames(sess);
                            CFRelease(sb);
                        }
                        CFRelease(bb);
                    }
                }
                VTDecompressionSessionInvalidate(sess);
                CFRelease(sess);
            }
            CFRelease(fmt);
            if (ctx.image) {
                res = [LPImage new];
                NSSize px = NSMakeSize(CGImageGetWidth(ctx.image), CGImageGetHeight(ctx.image));
                res.image = [[NSImage alloc] initWithCGImage:ctx.image size:px];
                res.pixels = px;
                res.isVideo = YES;
                res.duration = durNs > 0 ? (double)durNs / 1e9 : 0.0;
                CGImageRelease(ctx.image);
            }
        }
        free(scratch);
        redroom_media_drop(handle);
    }
    munmap((void *)bytes, len);
    close(fd);
    return res;
}

#pragma mark - Instant Lossless Remux (MKV/WebM/TS/AVI/FLV -> MP4)

static int CompareI64(const void *a, const void *b) {
    int64_t x = *(const int64_t *)a, y = *(const int64_t *)b;
    return (x > y) - (x < y);
}

static BOOL IsMP4PassthroughAudio(NSString *codecID) {
    return [codecID isEqualToString:LPS("A_AAC")] || [codecID hasPrefix:LPS("A_AAC/")] ||
           [codecID isEqualToString:LPS("A_MPEG/L3")] || [codecID isEqualToString:LPS("A_AC3")] ||
           [codecID isEqualToString:LPS("A_EAC3")] || [codecID isEqualToString:LPS("A_ALAC")];
}

BOOL LPRemuxFileToMP4Sync(NSString *srcPath, NSURL *dstURL) {
    int fd = -1; const uint8_t *bytes = NULL; size_t len = 0;
    if (!MMapFile(srcPath, &fd, &bytes, &len)) return NO;
    uint64_t handle = redroom_media_open(bytes, len);
    if (!handle) { munmap((void *)bytes, len); close(fd); return NO; }

    int64_t durNs = 0;
    NSArray<LPMediaTrackInfo *> *tracks = ReadMediaInfo(handle, bytes, len, &durNs, NULL);
    LPMediaTrackInfo *vTrack = nil, *aTrack = nil;
    for (LPMediaTrackInfo *t in tracks) {
        if (t.kind == 1 && (!vTrack || t.isDefault)) vTrack = t;
        else if (t.kind == 2 && (!aTrack || t.isDefault)) aTrack = t;
    }

    size_t scratchCap = 2 * 1024 * 1024;
    uint8_t *scratch = malloc(scratchCap);
    CMVideoFormatDescriptionRef vFmt = vTrack ? CreateVideoFormat(vTrack, NULL, 0) : NULL;
    CMAudioFormatDescriptionRef aFmt = (aTrack && IsMP4PassthroughAudio(aTrack.codecID)) ? CreateAudioFormat(aTrack) : NULL;
    BOOL ok = NO;

    // Pass 1: collect video PTS in decode order so B-frame streams get exact monotonic DTS (stts/ctts).
    size_t vCap = 1024, vCount = 0;
    int64_t *vRawPts = vFmt ? malloc(vCap * sizeof(int64_t)) : NULL;
    int64_t *vSortedPts = NULL;
    int64_t reorderLagNs = 0;
    if (vFmt && vRawPts) {
        LPMkvPacket pkt;
        while (redroom_media_next(handle, bytes, len, &pkt, scratch, scratchCap)) {
            if (pkt.track_num == vTrack.number && pkt.length > 0) {
                if (vCount >= vCap) {
                    vCap *= 2;
                    vRawPts = realloc(vRawPts, vCap * sizeof(int64_t));
                }
                vRawPts[vCount++] = MAX((int64_t)0, pkt.pts_ns);
            }
        }
        if (vCount > 0) {
            vSortedPts = malloc(vCount * sizeof(int64_t));
            memcpy(vSortedPts, vRawPts, vCount * sizeof(int64_t));
            qsort(vSortedPts, vCount, sizeof(int64_t), CompareI64);
            for (size_t i = 0; i < vCount; i++) {
                int64_t lag = vSortedPts[i] - vRawPts[i];
                if (lag > reorderLagNs) reorderLagNs = lag;
            }
        }
        redroom_media_seek(handle, bytes, len, 0);
    }

    [NSFileManager.defaultManager removeItemAtURL:dstURL error:nil];
    AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:dstURL fileType:AVFileTypeMPEG4 error:nil];
    if (writer && (vFmt || aFmt)) {
        AVAssetWriterInput *vIn = nil, *aIn = nil;
        if (vFmt && [writer canApplyOutputSettings:nil forMediaType:AVMediaTypeVideo]) {
            vIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:nil sourceFormatHint:vFmt];
            vIn.expectsMediaDataInRealTime = NO;
            if ([writer canAddInput:vIn]) [writer addInput:vIn]; else vIn = nil;
        }
        if (aFmt && [writer canApplyOutputSettings:nil forMediaType:AVMediaTypeAudio]) {
            aIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio outputSettings:nil sourceFormatHint:aFmt];
            aIn.expectsMediaDataInRealTime = NO;
            if ([writer canAddInput:aIn]) [writer addInput:aIn]; else aIn = nil;
        }
        if ((vIn || aIn) && [writer startWriting]) {
            [writer startSessionAtSourceTime:kCMTimeZero];
            NSMutableArray *vBufs = [NSMutableArray array];
            NSMutableArray *aBufs = [NSMutableArray array];
            NSUInteger vHead = 0, aHead = 0;
            BOOL eof = NO, vDone = (vIn == nil), aDone = (aIn == nil);
            LPMkvPacket pkt;
            size_t vIdx = 0;
            int64_t lastVDts90 = -1;
            int64_t lastAPts90 = -1;

            while (writer.status == AVAssetWriterStatusWriting) {
                @autoreleasepool {
                BOOL progressed = NO;
                while (!vDone && vHead < vBufs.count && vIn.isReadyForMoreMediaData) {
                    CMSampleBufferRef sb = (__bridge CMSampleBufferRef)vBufs[vHead++];
                    [vIn appendSampleBuffer:sb];
                    progressed = YES;
                }
                if (vHead > 0 && vHead == vBufs.count) { [vBufs removeAllObjects]; vHead = 0; }

                while (!aDone && aHead < aBufs.count && aIn.isReadyForMoreMediaData) {
                    CMSampleBufferRef sb = (__bridge CMSampleBufferRef)aBufs[aHead++];
                    [aIn appendSampleBuffer:sb];
                    progressed = YES;
                }
                if (aHead > 0 && aHead == aBufs.count) { [aBufs removeAllObjects]; aHead = 0; }

                if (eof && !vDone && vHead == vBufs.count) { [vIn markAsFinished]; vDone = YES; progressed = YES; }
                if (eof && !aDone && aHead == aBufs.count) { [aIn markAsFinished]; aDone = YES; progressed = YES; }
                if (vDone && aDone) break;

                BOOL wantMore = (!eof) && (
                    (!vDone && vHead == vBufs.count && vIn.isReadyForMoreMediaData) ||
                    (!aDone && aHead == aBufs.count && aIn.isReadyForMoreMediaData)
                );
                if (wantMore) {
                    if (!redroom_media_next(handle, bytes, len, &pkt, scratch, scratchCap)) {
                        eof = YES;
                        continue;
                    }
                    const uint8_t *p = PacketPtr(&pkt, bytes, len, scratch, scratchCap);
                    if (!pkt.length || !p) continue;
                    if (vIn && pkt.track_num == vTrack.number) {
                        CMBlockBufferRef bb = NULL;
                        if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, (size_t)pkt.length,
                                kCFAllocatorDefault, NULL, 0, (size_t)pkt.length, 0, &bb) == noErr && bb) {
                            CMBlockBufferReplaceDataBytes(p, bb, 0, (size_t)pkt.length);
                            int64_t rawPtsNs = MAX((int64_t)0, pkt.pts_ns);
                            int64_t dtsNs = (vSortedPts && vIdx < vCount) ? vSortedPts[vIdx] : rawPtsNs;
                            int64_t ptsNs = rawPtsNs + reorderLagNs;
                            if (ptsNs < dtsNs) ptsNs = dtsNs;
                            int64_t dts90 = (int64_t)llround((double)dtsNs * 90000.0 / 1e9);
                            if (dts90 <= lastVDts90) dts90 = lastVDts90 + 1;
                            lastVDts90 = dts90;
                            int64_t pts90 = (int64_t)llround((double)ptsNs * 90000.0 / 1e9);
                            if (pts90 < dts90) pts90 = dts90;
                            int64_t dur90 = 0;
                            if (vSortedPts && vIdx + 1 < vCount && vSortedPts[vIdx + 1] > vSortedPts[vIdx]) {
                                dur90 = (int64_t)llround((double)(vSortedPts[vIdx + 1] - vSortedPts[vIdx]) * 90000.0 / 1e9);
                            } else if (pkt.duration_ns > 0) {
                                dur90 = (int64_t)llround((double)pkt.duration_ns * 90000.0 / 1e9);
                            } else if (vTrack.defaultDurationNs > 0) {
                                dur90 = (int64_t)llround((double)vTrack.defaultDurationNs * 90000.0 / 1e9);
                            }
                            vIdx++;
                            CMSampleTimingInfo ti = {
                                .duration = dur90 > 0 ? CMTimeMake(dur90, 90000) : kCMTimeInvalid,
                                .presentationTimeStamp = CMTimeMake(pts90, 90000),
                                .decodeTimeStamp = reorderLagNs > 0 ? CMTimeMake(dts90, 90000) : kCMTimeInvalid,
                            };
                            size_t sz = (size_t)pkt.length;
                            CMSampleBufferRef sb = NULL;
                            if (CMSampleBufferCreateReady(kCFAllocatorDefault, bb, vFmt, 1, 1, &ti, 1, &sz, &sb) == noErr && sb) {
                                if (!(pkt.flags & 1)) {
                                    CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sb, true);
                                    if (att && CFArrayGetCount(att) > 0)
                                        CFDictionarySetValue((CFMutableDictionaryRef)CFArrayGetValueAtIndex(att, 0),
                                                             kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
                                }
                                [vBufs addObject:CFBridgingRelease(sb)];
                            }
                            CFRelease(bb);
                        }
                    } else if (aIn && pkt.track_num == aTrack.number) {
                        CMBlockBufferRef bb = NULL;
                        if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, (size_t)pkt.length,
                                kCFAllocatorDefault, NULL, 0, (size_t)pkt.length, 0, &bb) == noErr && bb) {
                            CMBlockBufferReplaceDataBytes(p, bb, 0, (size_t)pkt.length);
                            int64_t aPts90 = (int64_t)llround((double)(MAX((int64_t)0, pkt.pts_ns) + reorderLagNs) * 90000.0 / 1e9);
                            if (aPts90 <= lastAPts90) aPts90 = lastAPts90 + 1;
                            lastAPts90 = aPts90;
                            AudioStreamPacketDescription aspd = { .mStartOffset = 0, .mVariableFramesInPacket = 0, .mDataByteSize = (UInt32)pkt.length };
                            CMSampleBufferRef sb = NULL;
                            if (CMAudioSampleBufferCreateReadyWithPacketDescriptions(kCFAllocatorDefault, bb, aFmt, 1,
                                    CMTimeMake(aPts90, 90000), &aspd, &sb) == noErr && sb) {
                                [aBufs addObject:CFBridgingRelease(sb)];
                            }
                            CFRelease(bb);
                        }
                    }
                } else if (!progressed) {
                    usleep(500);
                }
                }
            }
            if (!vDone) [vIn markAsFinished];
            if (!aDone) [aIn markAsFinished];
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
            dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
            ok = (writer.status == AVAssetWriterStatusCompleted);
            if (!ok && writer.error) NSLog(@"Redroom remux failed: %@", writer.error);
        }
    }
    free(vRawPts);
    free(vSortedPts);
    if (!ok) [NSFileManager.defaultManager removeItemAtURL:dstURL error:nil];
    if (vFmt) CFRelease(vFmt);
    if (aFmt) CFRelease(aFmt);
    free(scratch);
    redroom_media_drop(handle);
    munmap((void *)bytes, len);
    close(fd);
    return ok;
}

typedef struct {
    AVAssetWriter *writer;
    AVAssetWriterInput *vIn;
    AVAssetWriterInputPixelBufferAdaptor *adaptor;
    double minStepSec;
    double lastPtsSec;
    BOOL started;
    NSInteger framesWritten;
} LPTranscodeCtx;

static void TranscodeDecodeCallback(void *refCon, void *frameRefCon, OSStatus status,
                                    VTDecodeInfoFlags flags, CVImageBufferRef imageBuffer,
                                    CMTime pts, CMTime dur) {
    LPTranscodeCtx *ctx = (LPTranscodeCtx *)refCon;
    if (status != noErr || !imageBuffer || ctx->writer.status != AVAssetWriterStatusWriting) return;
    double s = CMTimeGetSeconds(pts);
    if (!isfinite(s) || s < 0) s = ctx->framesWritten / 24.0;
    if (ctx->started && ctx->minStepSec > 0 && (s - ctx->lastPtsSec) < ctx->minStepSec) return;
    while (!ctx->vIn.isReadyForMoreMediaData && ctx->writer.status == AVAssetWriterStatusWriting) usleep(1000);
    if (ctx->writer.status != AVAssetWriterStatusWriting) return;
    CMTime outPts = CMTimeMake((int64_t)llround(s * 90000.0), 90000);
    if (ctx->started && s <= ctx->lastPtsSec) {
        s = ctx->lastPtsSec + 0.001;
        outPts = CMTimeMake((int64_t)llround(s * 90000.0), 90000);
    }
    if (!ctx->started) {
        [ctx->writer startSessionAtSourceTime:outPts];
        ctx->started = YES;
    }
    if ([ctx->adaptor appendPixelBuffer:imageBuffer withPresentationTime:outPts]) {
        ctx->lastPtsSec = s;
        ctx->framesWritten++;
    }
}

BOOL LPTranscodeDemuxedVideoToMP4(NSString *srcPath, NSURL *dstURL, LPVideoCompressPlan plan, BOOL hevc) {
    int fd = -1; const uint8_t *bytes = NULL; size_t len = 0;
    if (!MMapFile(srcPath, &fd, &bytes, &len)) return NO;
    uint64_t handle = redroom_media_open(bytes, len);
    if (!handle) { munmap((void *)bytes, len); close(fd); return NO; }

    int64_t durNs = 0;
    NSArray<LPMediaTrackInfo *> *tracks = ReadMediaInfo(handle, bytes, len, &durNs, NULL);
    LPMediaTrackInfo *vTrack = nil;
    for (LPMediaTrackInfo *t in tracks) if (t.kind == 1) { vTrack = t; break; }
    BOOL ok = NO;
    if (vTrack) {
        size_t scratchCap = 2 * 1024 * 1024;
        uint8_t *scratch = malloc(scratchCap);
        const uint8_t *firstFrame = NULL; size_t firstLen = 0; NSData *vp9Copy = nil;
        if ([vTrack.codecID isEqualToString:LPS("V_VP9")] && !vTrack.codecPrivate.length) {
            LPMkvPacket peek;
            while (redroom_media_next(handle, bytes, len, &peek, scratch, scratchCap)) {
                const uint8_t *p = PacketPtr(&peek, bytes, len, scratch, scratchCap);
                if (peek.track_num == vTrack.number && peek.length && p) {
                    vp9Copy = [NSData dataWithBytes:p length:MIN((size_t)16, (size_t)peek.length)];
                    firstFrame = vp9Copy.bytes; firstLen = vp9Copy.length;
                    break;
                }
            }
            redroom_media_seek(handle, bytes, len, 0);
        }
        CMVideoFormatDescriptionRef fmt = CreateVideoFormat(vTrack, firstFrame, firstLen);
        if (fmt) {
            [NSFileManager.defaultManager removeItemAtURL:dstURL error:nil];
            AVAssetWriter *writer = [AVAssetWriter assetWriterWithURL:dstURL fileType:AVFileTypeMPEG4 error:nil];
            writer.shouldOptimizeForNetworkUse = YES;
            NSMutableDictionary *comp = [@{
                AVVideoAverageBitRateKey: @(plan.video_bps),
                AVVideoMaxKeyFrameIntervalDurationKey: @2.0,
            } mutableCopy];
            if (!hevc) comp[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel;
            NSDictionary *vSettings = @{
                AVVideoCodecKey: hevc ? AVVideoCodecTypeHEVC : AVVideoCodecTypeH264,
                AVVideoWidthKey: @(plan.out_width),
                AVVideoHeightKey: @(plan.out_height),
                AVVideoScalingModeKey: AVVideoScalingModeResizeAspectFill,
                AVVideoCompressionPropertiesKey: comp,
            };
            AVAssetWriterInput *vIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo outputSettings:vSettings];
            vIn.expectsMediaDataInRealTime = NO;
            NSDictionary *pbAttrs = @{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) };
            AVAssetWriterInputPixelBufferAdaptor *adaptor =
                [AVAssetWriterInputPixelBufferAdaptor assetWriterInputPixelBufferAdaptorWithAssetWriterInput:vIn sourcePixelBufferAttributes:pbAttrs];
            if (writer && [writer canAddInput:vIn]) {
                [writer addInput:vIn];
                if ([writer startWriting]) {
                    LPTranscodeCtx ctx = {
                        .writer = writer, .vIn = vIn, .adaptor = adaptor,
                        .minStepSec = plan.max_fps > 0 ? (0.85 / (double)plan.max_fps) : 0.0,
                        .lastPtsSec = -1.0, .started = NO, .framesWritten = 0,
                    };
                    VTDecompressionOutputCallbackRecord cb = { TranscodeDecodeCallback, &ctx };
                    VTDecompressionSessionRef sess = NULL;
                    if (VTDecompressionSessionCreate(kCFAllocatorDefault, fmt, NULL, (__bridge CFDictionaryRef)pbAttrs, &cb, &sess) == noErr && sess) {
                        LPMkvPacket pkt;
                        while (writer.status == AVAssetWriterStatusWriting &&
                               redroom_media_next(handle, bytes, len, &pkt, scratch, scratchCap)) {
                            const uint8_t *p = PacketPtr(&pkt, bytes, len, scratch, scratchCap);
                            if (pkt.track_num != vTrack.number || !pkt.length || !p) continue;
                            CMBlockBufferRef bb = NULL;
                            if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, (size_t)pkt.length,
                                    kCFAllocatorDefault, NULL, 0, (size_t)pkt.length, 0, &bb) == noErr && bb) {
                                CMBlockBufferReplaceDataBytes(p, bb, 0, (size_t)pkt.length);
                                CMSampleTimingInfo ti = {
                                    .duration = pkt.duration_ns > 0 ? CMTimeMake(pkt.duration_ns, 1000000000) : kCMTimeInvalid,
                                    .presentationTimeStamp = CMTimeMake(MAX((int64_t)0, pkt.pts_ns), 1000000000),
                                    .decodeTimeStamp = kCMTimeInvalid,
                                };
                                size_t sz = (size_t)pkt.length;
                                CMSampleBufferRef sb = NULL;
                                if (CMSampleBufferCreateReady(kCFAllocatorDefault, bb, fmt, 1, 1, &ti, 1, &sz, &sb) == noErr && sb) {
                                    VTDecompressionSessionDecodeFrame(sess, sb, 0, NULL, NULL);
                                    CFRelease(sb);
                                }
                                CFRelease(bb);
                            }
                        }
                        VTDecompressionSessionWaitForAsynchronousFrames(sess);
                        VTDecompressionSessionInvalidate(sess);
                        CFRelease(sess);
                    }
                    [vIn markAsFinished];
                    dispatch_semaphore_t done = dispatch_semaphore_create(0);
                    [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
                    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
                    ok = (writer.status == AVAssetWriterStatusCompleted && ctx.framesWritten > 0);
                }
            }
            if (!ok) [NSFileManager.defaultManager removeItemAtURL:dstURL error:nil];
            CFRelease(fmt);
        }
        free(scratch);
    }
    redroom_media_drop(handle);
    munmap((void *)bytes, len);
    close(fd);
    return ok;
}

void LPRemuxToMP4(LPHost *target, NSString *path) {
    if (!LPCanReadDiskFile(path) || !LPIsDemuxedPath(path) || LPIsAudioPath(path)) return;
    NSURL *src = [NSURL fileURLWithPath:path];
    NSURL *dir = src.URLByDeletingLastPathComponent;
    NSString *stem = path.lastPathComponent.stringByDeletingPathExtension;
    NSURL *dst = [dir URLByAppendingPathComponent:[stem stringByAppendingString:LPS(".mp4")]];
    for (int n = 2; n < 1000 && [NSFileManager.defaultManager fileExistsAtPath:dst.path]; n++)
        dst = [dir URLByAppendingPathComponent:[NSString stringWithFormat:@"%@ %d.mp4", stem, n]];

    LPToastCOnHost(target, "Remuxing to MP4 losslessly…");
    LPSetDockProgress(0.2);
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL ok = LPRemuxFileToMP4Sync(path, dst);
        LPSetDockProgress(-1.0);
        double elapsed = CFAbsoluteTimeGetCurrent() - t0;
        if (ok) {
            LPShowExportResultChip(target, dst, [NSString stringWithFormat:@"Remuxed %@ in %.1fs", dst.lastPathComponent, elapsed]);
            dispatch_async(dispatch_get_main_queue(), ^{ [target dispatch:LPS("changed") value:@"" number:0]; });
        } else {
            LPToastAndChangeOnHostMain(target, LPS("Couldn’t remux codec into MP4 container"), NO);
        }
    });
}

#pragma mark - On-the-Fly Local HLS (fMP4) AirPlay Server (Zero Disk Writes)

typedef struct {
    const uint8_t *bytes;
    size_t length;
    int64_t ptsNs;
    int64_t durNs;
    BOOL isKey;
} LPHlsRawPkt;

typedef struct {
    const LPHlsRawPkt *pkts;
    size_t count;
    size_t idx;
    AudioStreamPacketDescription curDesc;
} LPAudioDecFeed;

static OSStatus AudioDecInputProc(AudioConverterRef conv, UInt32 *ioNumberDataPackets,
                                  AudioBufferList *ioData, AudioStreamPacketDescription **outDataPacketDescription,
                                  void *inUserData) {
    LPAudioDecFeed *f = (LPAudioDecFeed *)inUserData;
    if (f->idx >= f->count) {
        *ioNumberDataPackets = 0;
        ioData->mBuffers[0].mData = NULL;
        ioData->mBuffers[0].mDataByteSize = 0;
        return noErr;
    }
    const LPHlsRawPkt *p = &f->pkts[f->idx++];
    ioData->mBuffers[0].mData = (void *)p->bytes;
    ioData->mBuffers[0].mDataByteSize = (UInt32)p->length;
    *ioNumberDataPackets = 1;
    if (outDataPacketDescription) {
        f->curDesc.mStartOffset = 0;
        f->curDesc.mVariableFramesInPacket = 0;
        f->curDesc.mDataByteSize = (UInt32)p->length;
        *outDataPacketDescription = &f->curDesc;
    }
    return noErr;
}

typedef struct {
    const uint8_t *pcm;
    size_t totalBytes;
    size_t offset;
    uint32_t bytesPerFrame;
} LPAudioEncFeed;

static OSStatus AudioEncInputProc(AudioConverterRef conv, UInt32 *ioNumberDataPackets,
                                  AudioBufferList *ioData, AudioStreamPacketDescription **outDataPacketDescription,
                                  void *inUserData) {
    LPAudioEncFeed *f = (LPAudioEncFeed *)inUserData;
    size_t remFrames = (f->totalBytes - f->offset) / f->bytesPerFrame;
    if (remFrames == 0) {
        *ioNumberDataPackets = 0;
        ioData->mBuffers[0].mData = NULL;
        ioData->mBuffers[0].mDataByteSize = 0;
        return noErr;
    }
    UInt32 give = (UInt32)MIN((size_t)(*ioNumberDataPackets), remFrames);
    ioData->mBuffers[0].mData = (void *)(f->pcm + f->offset);
    ioData->mBuffers[0].mDataByteSize = give * f->bytesPerFrame;
    f->offset += (size_t)give * f->bytesPerFrame;
    *ioNumberDataPackets = give;
    return noErr;
}

static CMAudioFormatDescriptionRef CreateAAC48kStereoFormat(void) {
    AudioStreamBasicDescription asbd = {0};
    asbd.mSampleRate = 48000.0;
    asbd.mFormatID = kAudioFormatMPEG4AAC;
    asbd.mChannelsPerFrame = 2;
    asbd.mFramesPerPacket = 1024;
    static const uint8_t kAsc[2] = {0x11, 0x90}; // AAC-LC, 48 kHz, 2 ch
    NSData *esds = BuildESDSFromASC(kAsc, sizeof(kAsc));
    CMAudioFormatDescriptionRef fmt = NULL;
    CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &asbd, 0, NULL, esds.length, esds.bytes, NULL, &fmt);
    return fmt;
}

// Universal +1.0s HLS media timeline base (90,000 ticks) so B-frame negative DTS on seg_0
// never clamps to 0 in AVAssetWriter, keeping seg_0..N video, audio, and WebVTT locked to 0.000ms.
static const int64_t kHlsBaseOffsetNs = 1000000000LL;
static const int64_t kHlsBaseOffset90 = 90000LL;

// Encodes interleaved 48 kHz 2-channel Float32 PCM into priming-compensated AAC-LC packets.
static NSArray<NSData *> *EncodeFloat32StereoPCMToAAC(const void *pcmBytes, size_t pcmLen,
                                                      int64_t firstInNs, int64_t segStartNs,
                                                      int64_t cutPtsNs, BOOL isLast,
                                                      int64_t *outFirstAacNs) {
    if (!pcmBytes || pcmLen < 1024 * 8) return nil;
    AudioStreamBasicDescription pcmAsbd = {0};
    pcmAsbd.mSampleRate = 48000.0;
    pcmAsbd.mFormatID = kAudioFormatLinearPCM;
    pcmAsbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    pcmAsbd.mChannelsPerFrame = 2;
    pcmAsbd.mBitsPerChannel = 32;
    pcmAsbd.mBytesPerFrame = 8;
    pcmAsbd.mFramesPerPacket = 1;
    pcmAsbd.mBytesPerPacket = 8;

    AudioStreamBasicDescription aacAsbd = {0};
    aacAsbd.mSampleRate = 48000.0;
    aacAsbd.mFormatID = kAudioFormatMPEG4AAC;
    aacAsbd.mChannelsPerFrame = 2;
    aacAsbd.mFramesPerPacket = 1024;
    AudioConverterRef enc = NULL;
    if (AudioConverterNew(&pcmAsbd, &aacAsbd, &enc) != noErr || !enc) return nil;
    UInt32 br = 192000;
    AudioConverterSetProperty(enc, kAudioConverterEncodeBitRate, sizeof(br), &br);

    AudioConverterPrimeInfo primeInfo = {0, 0};
    UInt32 primeSz = sizeof(primeInfo);
    if (AudioConverterGetProperty(enc, kAudioConverterPrimeInfo, &primeSz, &primeInfo) != noErr) {
        primeInfo.leadingFrames = 2112;
    }

    NSMutableArray<NSData *> *rawAac = [NSMutableArray arrayWithCapacity:340];
    LPAudioEncFeed ef = { pcmBytes, pcmLen, 0, pcmAsbd.mBytesPerFrame };
    uint8_t outPkt[4096];
    for (;;) {
        UInt32 nPkts = 1;
        AudioBufferList abl = { .mNumberBuffers = 1, .mBuffers = {{ .mNumberChannels = 2, .mDataByteSize = sizeof(outPkt), .mData = outPkt }} };
        AudioStreamPacketDescription outDesc = {0};
        OSStatus st = AudioConverterFillComplexBuffer(enc, AudioEncInputProc, &ef, &nPkts, &abl, &outDesc);
        if (nPkts == 1 && outDesc.mDataByteSize > 0) {
            [rawAac addObject:[NSData dataWithBytes:outPkt + outDesc.mStartOffset length:outDesc.mDataByteSize]];
        }
        if (st != noErr || nPkts == 0) break;
    }
    AudioConverterDispose(enc);
    if (!rawAac.count) return nil;

    // Trim encoder priming silence + pre-roll samples so AAC packet 0 lands squarely on segStartNs
    // and never overlaps cutPtsNs of the next segment.
    int64_t leadSamples = (int64_t)primeInfo.leadingFrames;
    int64_t skipPcm = (segStartNs > firstInNs) ? (int64_t)llround((double)(segStartNs - firstInNs) * 48000.0 / 1e9) : 0;
    int64_t dropFrames = MAX((int64_t)0, (skipPcm + leadSamples + 512) / 1024);
    if ((NSUInteger)dropFrames >= rawAac.count) dropFrames = 0;

    int64_t firstKeptNs = firstInNs + (int64_t)llround((double)(dropFrames * 1024 - leadSamples) * 1e9 / 48000.0);
    if (firstKeptNs < 0) firstKeptNs = 0;
    if (outFirstAacNs) *outFirstAacNs = firstKeptNs;

    NSUInteger keepCount = rawAac.count - (NSUInteger)dropFrames;
    if (!isLast && cutPtsNs > firstKeptNs) {
        NSUInteger maxFrames = (NSUInteger)MAX((int64_t)1, (int64_t)llround((double)(cutPtsNs - firstKeptNs) * 48000.0 / (1e9 * 1024.0)));
        if (keepCount > maxFrames) keepCount = maxFrames;
    }
    return [rawAac subarrayWithRange:NSMakeRange((NSUInteger)dropFrames, keepCount)];
}

// Transcodes one ~6s segment of AC-3/E-AC-3/Opus/FLAC/PCM packets to AAC-LC 48kHz stereo in memory (~6 ms),
// priming the encoder with real pre-roll audio and stripping AudioConverterPrimeInfo delay so
// there is zero +44ms lag, zero segment-boundary click, and zero A/V drift.
static NSArray<NSData *> *TranscodeAudioSliceToAAC(CMAudioFormatDescriptionRef srcFmt,
                                                   const LPHlsRawPkt *pkts, size_t count,
                                                   int64_t codecDelayNs,
                                                   int64_t segStartNs, int64_t cutPtsNs, BOOL isLast,
                                                   int64_t *outFirstAacNs) {
    if (!srcFmt || !count) return nil;
    const AudioStreamBasicDescription *srcAsbd = CMAudioFormatDescriptionGetStreamBasicDescription(srcFmt);
    if (!srcAsbd) return nil;

    AudioStreamBasicDescription pcmAsbd = {0};
    pcmAsbd.mSampleRate = 48000.0;
    pcmAsbd.mFormatID = kAudioFormatLinearPCM;
    pcmAsbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    pcmAsbd.mChannelsPerFrame = 2;
    pcmAsbd.mBitsPerChannel = 32;
    pcmAsbd.mBytesPerFrame = 8;
    pcmAsbd.mFramesPerPacket = 1;
    pcmAsbd.mBytesPerPacket = 8;

    AudioConverterRef dec = NULL;
    if (AudioConverterNew(srcAsbd, &pcmAsbd, &dec) != noErr || !dec) return nil;
    size_t magicLen = 0;
    const void *magic = CMAudioFormatDescriptionGetMagicCookie(srcFmt, &magicLen);
    if (magic && magicLen > 0) AudioConverterSetProperty(dec, kAudioConverterDecompressionMagicCookie, (UInt32)magicLen, magic);

    NSMutableData *pcmBuf = [NSMutableData dataWithCapacity:(NSUInteger)(48000 * 8 * 8)];
    LPAudioDecFeed df = { pkts, count, 0, {0} };
    uint8_t chunk[32768];
    for (;;) {
        UInt32 outFrames = sizeof(chunk) / pcmAsbd.mBytesPerFrame;
        AudioBufferList abl = { .mNumberBuffers = 1, .mBuffers = {{ .mNumberChannels = 2, .mDataByteSize = sizeof(chunk), .mData = chunk }} };
        OSStatus st = AudioConverterFillComplexBuffer(dec, AudioDecInputProc, &df, &outFrames, &abl, NULL);
        if (outFrames > 0) [pcmBuf appendBytes:chunk length:outFrames * pcmAsbd.mBytesPerFrame];
        if (st != noErr || outFrames == 0) break;
    }
    AudioConverterDispose(dec);
    return EncodeFloat32StereoPCMToAAC(pcmBuf.bytes, pcmBuf.length,
                                       pkts[0].ptsNs - codecDelayNs, segStartNs, cutPtsNs, isLast, outFirstAacNs);
}

static NSString *FindLANIPv4(void) {
    NSString *best = nil;
    struct ifaddrs *ifap = NULL;
    if (getifaddrs(&ifap) == 0 && ifap) {
        for (struct ifaddrs *ifa = ifap; ifa; ifa = ifa->ifa_next) {
            if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
            unsigned int fl = ifa->ifa_flags;
            if (!(fl & IFF_UP) || (fl & IFF_LOOPBACK)) continue;
            char ip[INET_ADDRSTRLEN];
            struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
            if (!inet_ntop(AF_INET, &sin->sin_addr, ip, sizeof(ip))) continue;
            if (strncmp(ip, "169.254.", 8) == 0) continue; // skip link-local self-assigned
            NSString *s = LPS(ip);
            if (ifa->ifa_name && (strcmp(ifa->ifa_name, "en0") == 0 || strcmp(ifa->ifa_name, "en1") == 0)) {
                best = s;
                break;
            }
            if (!best) best = s;
        }
        freeifaddrs(ifap);
    }
    return best ?: LPS("127.0.0.1");
}

static NSString *LPFmt(const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *s = [[NSString alloc] initWithFormat:LPS(fmt) arguments:ap];
    va_end(ap);
    return s;
}

static BOOL SendAllBytes(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t n = send(fd, p, len, 0);
        if (n <= 0) { if (n < 0 && errno == EINTR) continue; return NO; }
        p += n; len -= (size_t)n;
    }
    return YES;
}

// Patch moof/mfhd sequence_number (4-byte BE uint32 at mfhd+12) so every fMP4 segment has monotonic CMAF numbering.
static void PatchMoofSequenceNumber(NSMutableData *seg, uint32_t seqNum) {
    uint8_t *b = seg.mutableBytes;
    size_t len = seg.length, off = 0;
    while (off + 8 <= len) {
        uint32_t sz = ((uint32_t)b[off] << 24) | ((uint32_t)b[off + 1] << 16) | ((uint32_t)b[off + 2] << 8) | b[off + 3];
        if (sz < 8 || off + sz > len) break;
        if (memcmp(b + off + 4, "moof", 4) == 0) {
            size_t c = off + 8, end = off + sz;
            while (c + 8 <= end) {
                uint32_t csz = ((uint32_t)b[c] << 24) | ((uint32_t)b[c + 1] << 16) | ((uint32_t)b[c + 2] << 8) | b[c + 3];
                if (csz < 8 || c + csz > end) break;
                if (memcmp(b + c + 4, "mfhd", 4) == 0 && csz >= 16) {
                    b[c + 12] = (uint8_t)(seqNum >> 24);
                    b[c + 13] = (uint8_t)(seqNum >> 16);
                    b[c + 14] = (uint8_t)(seqNum >> 8);
                    b[c + 15] = (uint8_t)(seqNum & 0xFF);
                    return;
                }
                c += csz;
            }
        }
        off += sz;
    }
}

static BOOL IsTextSubtitleCodec(NSString *codecID) {
    if (!codecID.length) return NO;
    return [codecID isEqualToString:LPS("S_TEXT/UTF8")] ||
           [codecID isEqualToString:LPS("S_TEXT/ASS")] ||
           [codecID isEqualToString:LPS("S_TEXT/SSA")] ||
           [codecID isEqualToString:LPS("S_TEXT/WEBVTT")] ||
           [codecID isEqualToString:LPS("S_TEXT/ASCII")];
}

static void FormatVttMs(int64_t ms, char *out, size_t cap) {
    if (ms < 0) ms = 0;
    long long h = ms / 3600000LL;
    long long m = (ms / 60000LL) % 60LL;
    long long s = (ms / 1000LL) % 60LL;
    long long r = ms % 1000LL;
    snprintf(out, cap, "%02lld:%02lld:%02lld.%03lld", h, m, s, r);
}

static NSData *BuildWebVttData(NSArray<LPSubCue *> *cues, int64_t segStartMs, int64_t segEndMs, double delaySec, int64_t mpegTsBase90) {
    NSMutableString *vtt = [NSMutableString stringWithCapacity:512];
    if (mpegTsBase90 >= 0) {
        [vtt appendFormat:LPS("WEBVTT\nX-TIMESTAMP-MAP=LOCAL:00:00:00.000,MPEGTS:%lld\n\n"), (long long)mpegTsBase90];
    } else {
        [vtt appendString:LPS("WEBVTT\n\n")];
    }
    int64_t delayMs = (int64_t)llround(delaySec * 1000.0);
    char sBuf[32], eBuf[32];
    for (LPSubCue *c in cues) {
        int64_t cs = c.startMs + delayMs;
        int64_t ce = c.endMs + delayMs;
        if (ce <= segStartMs || cs >= segEndMs) continue;
        if (cs < 0) cs = 0;
        if (ce <= cs) ce = cs + 500;
        FormatVttMs(cs, sBuf, sizeof(sBuf));
        FormatVttMs(ce, eBuf, sizeof(eBuf));
        NSString *txt = [c.text stringByReplacingOccurrencesOfString:LPS("-->") withString:LPS("->")];
        if (!txt.length) continue;
        [vtt appendFormat:LPS("%s --> %s\n%@\n\n"), sBuf, eBuf, txt];
    }
    return [vtt dataUsingEncoding:NSUTF8StringEncoding];
}

LP_DIRECT_MEMBERS
@interface LPHlsSubTrack : NSObject
@property (nonatomic) BOOL isExternal;
@property (nonatomic) uint64_t trackNum;
@property (nonatomic) BOOL isAss;
@property (nonatomic) BOOL isDefault;
@property (nonatomic) NSString *name;
@property (nonatomic) NSString *lang;
@property (nonatomic) NSArray<LPSubCue *> *cues;
@end
@implementation LPHlsSubTrack
@end

LP_DIRECT_MEMBERS
@interface LPHlsAudioTrack : NSObject
@property (nonatomic) LPMediaTrackInfo *track;
@property (nonatomic) BOOL isDefault;
@property (nonatomic) BOOL transcode;
@property (nonatomic) uint32_t channels;
@property (nonatomic) NSString *name;
@property (nonatomic) NSString *lang;
@property (nonatomic) NSString *codecStr;
@property (nonatomic) NSData *hdrData;
- (CMAudioFormatDescriptionRef)fmt;
- (CMAudioFormatDescriptionRef)srcFmt;
- (void)setFmt:(CMAudioFormatDescriptionRef)f;
- (void)setSrcFmt:(CMAudioFormatDescriptionRef)f;
@end
@implementation LPHlsAudioTrack {
    CMAudioFormatDescriptionRef _fmt;
    CMAudioFormatDescriptionRef _srcFmt;
}
- (void)dealloc {
    if (_fmt) CFRelease(_fmt);
    if (_srcFmt) CFRelease(_srcFmt);
}
- (CMAudioFormatDescriptionRef)fmt { return _fmt; }
- (CMAudioFormatDescriptionRef)srcFmt { return _srcFmt; }
- (void)setFmt:(CMAudioFormatDescriptionRef)f {
    if (_fmt) CFRelease(_fmt);
    _fmt = f ? (CMAudioFormatDescriptionRef)CFRetain(f) : NULL;
}
- (void)setSrcFmt:(CMAudioFormatDescriptionRef)f {
    if (_srcFmt) CFRelease(_srcFmt);
    _srcFmt = f ? (CMAudioFormatDescriptionRef)CFRetain(f) : NULL;
}
@end

LP_DIRECT_MEMBERS
@interface LPHlsSegCollector : NSObject <AVAssetWriterDelegate>
@property (nonatomic) NSData *headerData;
@property (nonatomic) NSMutableData *mediaData;
@end
@implementation LPHlsSegCollector
- (void)assetWriter:(AVAssetWriter *)w didOutputSegmentData:(NSData *)d segmentType:(AVAssetSegmentType)t {
    if (t == AVAssetSegmentTypeInitialization) self.headerData = [d copy];
    else {
        if (!self.mediaData) self.mediaData = [NSMutableData dataWithCapacity:d.length];
        [self.mediaData appendData:d];
    }
}
@end

static NSArray<AVMetadataItem *> *BuildWriterMetadata(NSString *title, NSData *artworkJPEG) {
    NSMutableArray<AVMetadataItem *> *items = [NSMutableArray arrayWithCapacity:2];
    if (title.length) {
        AVMutableMetadataItem *tm = [AVMutableMetadataItem metadataItem];
        tm.keySpace = AVMetadataKeySpaceCommon;
        tm.key = AVMetadataCommonKeyTitle;
        tm.value = title;
        [items addObject:tm];
    }
    if (artworkJPEG.length) {
        AVMutableMetadataItem *am = [AVMutableMetadataItem metadataItem];
        am.keySpace = AVMetadataKeySpaceCommon;
        am.key = AVMetadataCommonKeyArtwork;
        am.dataType = (__bridge NSString *)kCMMetadataBaseDataType_JPEG;
        am.value = artworkJPEG;
        [items addObject:am];
    }
    return items.count ? items : nil;
}

// Hardware-encodes a CGImageRef into a crisp 1-frame fMP4 still (init + media) for AirPlay Photos/Slideshows (~8 ms).
typedef struct {
    CMSampleBufferRef sample;
    dispatch_semaphore_t sem;
} LPPhotoEncCtx;

static void PhotoEncCallback(void *outRefCon, void *srcRefCon, OSStatus status,
                             VTEncodeInfoFlags infoFlags, CMSampleBufferRef sb) {
    LPPhotoEncCtx *ctx = (LPPhotoEncCtx *)outRefCon;
    if (status == noErr && sb && !ctx->sample) ctx->sample = (CMSampleBufferRef)CFRetain(sb);
    dispatch_semaphore_signal(ctx->sem);
}

static BOOL EncodePhotoToH264StillFMP4(CGImageRef cg, NSString *title, NSData **outInit, NSData **outMedia,
                                       uint32_t *outW, uint32_t *outH) {
    if (!cg) return NO;
    size_t sw = CGImageGetWidth(cg), sh = CGImageGetHeight(cg);
    if (sw < 2 || sh < 2) return NO;
    // Target crisp 16:9 TV frame (3840x2160 if 4K source, else 1920x1080) with black pillarbox/letterbox.
    uint32_t cw = (sw > 2200 || sh > 1400) ? 3840 : 1920;
    uint32_t ch = (cw == 3840) ? 2160 : 1080;

    CVPixelBufferRef pb = NULL;
    NSDictionary *pbAttrs = @{
        (id)kCVPixelBufferCGImageCompatibilityKey: @YES,
        (id)kCVPixelBufferCGBitmapContextCompatibilityKey: @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };
    if (CVPixelBufferCreate(kCFAllocatorDefault, cw, ch, kCVPixelFormatType_32BGRA,
                            (__bridge CFDictionaryRef)pbAttrs, &pb) != kCVReturnSuccess || !pb) return NO;
    CVPixelBufferLockBaseAddress(pb, 0);
    CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    CGContextRef gc = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(pb), cw, ch, 8,
                                            CVPixelBufferGetBytesPerRow(pb), cs,
                                            kCGBitmapByteOrder32Little | kCGImageAlphaPremultipliedFirst);
    if (gc) {
        CGContextSetRGBFillColor(gc, 0, 0, 0, 1);
        CGContextFillRect(gc, CGRectMake(0, 0, cw, ch));
        CGFloat scale = MIN((CGFloat)cw / (CGFloat)sw, (CGFloat)ch / (CGFloat)sh);
        CGFloat dw = floor((CGFloat)sw * scale), dh = floor((CGFloat)sh * scale);
        CGFloat dx = floor(((CGFloat)cw - dw) * 0.5), dy = floor(((CGFloat)ch - dh) * 0.5);
        CGContextSetInterpolationQuality(gc, kCGInterpolationHigh);
        CGContextDrawImage(gc, CGRectMake(dx, dy, dw, dh), cg);
        CGContextRelease(gc);
    }
    CGColorSpaceRelease(cs);
    CVPixelBufferUnlockBaseAddress(pb, 0);

    LPPhotoEncCtx ctx = { NULL, dispatch_semaphore_create(0) };
    VTCompressionSessionRef sess = NULL;
    if (VTCompressionSessionCreate(kCFAllocatorDefault, (int32_t)cw, (int32_t)ch, kCMVideoCodecType_H264,
                                   NULL, NULL, NULL, PhotoEncCallback, &ctx, &sess) != noErr || !sess) {
        CVPixelBufferRelease(pb);
        return NO;
    }
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_High_AutoLevel);
    float q = 0.85f;
    CFNumberRef qn = CFNumberCreate(kCFAllocatorDefault, kCFNumberFloatType, &q);
    VTSessionSetProperty(sess, kVTCompressionPropertyKey_Quality, qn);
    CFRelease(qn);
    VTCompressionSessionPrepareToEncodeFrames(sess);
    VTCompressionSessionEncodeFrame(sess, pb, CMTimeMake(0, 90000), CMTimeMake(5400000, 90000), NULL, NULL, NULL);
    VTCompressionSessionCompleteFrames(sess, kCMTimeInvalid);
    dispatch_semaphore_wait(ctx.sem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC));
    VTCompressionSessionInvalidate(sess);
    CFRelease(sess);
    CVPixelBufferRelease(pb);
    if (!ctx.sample) return NO;

    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(ctx.sample);
    AVAssetWriter *writer = [[AVAssetWriter alloc] initWithContentType:UTTypeMPEG4Movie];
    writer.outputFileTypeProfile = AVFileTypeProfileMPEG4AppleHLS;
    writer.preferredOutputSegmentInterval = kCMTimeIndefinite;
    writer.movieTimeScale = 90000;
    writer.metadata = BuildWriterMetadata(title, nil);
    LPHlsSegCollector *col = [LPHlsSegCollector new];
    writer.delegate = col;
    AVAssetWriterInput *vIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                 outputSettings:nil sourceFormatHint:fmt];
    vIn.expectsMediaDataInRealTime = NO;
    vIn.mediaTimeScale = 90000;
    BOOL ok = NO;
    if ([writer canAddInput:vIn]) {
        [writer addInput:vIn];
        if ([writer startWriting]) {
            [writer startSessionAtSourceTime:kCMTimeZero];
            while (!vIn.isReadyForMoreMediaData) usleep(100);
            [vIn appendSampleBuffer:ctx.sample];
            [vIn markAsFinished];
            dispatch_semaphore_t done = dispatch_semaphore_create(0);
            [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
            dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
            if (writer.status == AVAssetWriterStatusCompleted && col.headerData.length && col.mediaData.length) {
                PatchMoofSequenceNumber(col.mediaData, 1);
                if (outInit) *outInit = col.headerData;
                if (outMedia) *outMedia = col.mediaData;
                if (outW) *outW = cw;
                if (outH) *outH = ch;
                ok = YES;
            }
        }
    }
    CFRelease(ctx.sample);
    return ok;
}

static uint32_t ReverseBits32(uint32_t v) {
    v = ((v >> 1) & 0x55555555u) | ((v & 0x55555555u) << 1);
    v = ((v >> 2) & 0x33333333u) | ((v & 0x33333333u) << 2);
    v = ((v >> 4) & 0x0F0F0F0Fu) | ((v & 0x0F0F0F0Fu) << 4);
    v = ((v >> 8) & 0x00FF00FFu) | ((v & 0x00FF00FFu) << 8);
    return (v >> 16) | (v << 16);
}

static NSString *FormatHEVCCodecString(const uint8_t *cp, size_t len) {
    if (!cp || len < 13) return LPS("hvc1.1.6.L120.90");
    unsigned space = (cp[1] >> 6) & 0x03;
    unsigned tier  = (cp[1] >> 5) & 0x01;
    unsigned prof  = cp[1] & 0x1F;
    if (!prof) prof = 1;
    uint32_t compat = ((uint32_t)cp[2] << 24) | ((uint32_t)cp[3] << 16) | ((uint32_t)cp[4] << 8) | cp[5];
    uint32_t compatRev = ReverseBits32(compat);
    if (!compatRev) compatRev = (prof == 2) ? 4u : 6u;
    unsigned level = cp[12] ? cp[12] : 120u;
    const char *spaceStr = (space == 1) ? "A" : (space == 2 ? "B" : (space == 3 ? "C" : ""));
    NSMutableString *s = [NSMutableString stringWithFormat:@"hvc1.%s%u.%X.%c%u",
                          spaceStr, prof, compatRev, tier ? 'H' : 'L', level];
    int lastNonZero = -1;
    for (int i = 0; i < 6; i++) if (cp[6 + i] != 0) lastNonZero = i;
    if (lastNonZero >= 0) {
        for (int i = 0; i <= lastNonZero; i++) [s appendFormat:@".%02X", cp[6 + i]];
    } else {
        [s appendString:LPS(".90")];
    }
    return s;
}

static NSString *ExtractCodecStringFromFormatDesc(CMVideoFormatDescriptionRef vf, BOOL isAVC, BOOL isHEVC) {
    NSString *fallback = isHEVC ? LPS("hvc1.1.6.L120.90") : LPS("avc1.640028");
    if (!vf) return fallback;
    CFDictionaryRef exts = CMFormatDescriptionGetExtensions(vf);
    if (!exts) return fallback;
    NSDictionary *atoms = (__bridge NSDictionary *)CFDictionaryGetValue(exts, kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms);
    if (![atoms isKindOfClass:NSDictionary.class]) return fallback;
    if (isAVC) {
        NSData *avcC = atoms[LPS("avcC")];
        if ([avcC isKindOfClass:NSData.class] && avcC.length >= 4) {
            const uint8_t *cp = avcC.bytes;
            return LPFmt("avc1.%02x%02x%02x", cp[1], cp[2], cp[3]);
        }
    } else if (isHEVC) {
        NSData *hvcC = atoms[LPS("hvcC")];
        if ([hvcC isKindOfClass:NSData.class] && hvcC.length >= 13) {
            return FormatHEVCCodecString(hvcC.bytes, hvcC.length);
        }
    }
    return fallback;
}

static BOOL FindSubLangByCode(NSString *code, NSString **outIso3, NSString **outBcp47, NSString **outName);

LP_DIRECT_MEMBERS
@interface LPHlsServer : NSObject
@property (nonatomic, readonly) NSURL *playlistURL;
@property (nonatomic, readonly) NSURL *mediaURL;
@property (nonatomic, readonly) NSURL *artworkURL;
@property (nonatomic, readonly) NSString *mediaContentType;
@property (nonatomic, readonly) BOOL isHlsMode;
@property (nonatomic, readonly) NSString *rejectReason;
@property (nonatomic, readonly) NSString *lanIP;
@property (nonatomic, readonly) BOOL isLocalhostOnly;
@property (nonatomic, readonly) BOOL isPhotoMode;
@property (nonatomic, readonly) NSUInteger subtitleTrackCount;
@property (nonatomic, readonly) NSUInteger audioTrackCount;
@property (nonatomic, readonly) BOOL hasTrickPlay;
- (BOOL)startWithPath:(NSString *)path
  preferredAudioTrack:(uint64_t)prefAudio
       activeSubTrack:(uint64_t)activeSub
         externalSubs:(NSArray<LPSubCue *> *)extSubs
      externalSubName:(NSString *)extName
      externalSubLang:(NSString *)extLang
  externalSubsEnabled:(BOOL)extEnabled
          subDelaySec:(double)subDelay
           initialSec:(double)initialSec
             chapters:(NSArray<LPChapter *> *)chapters
          artworkJPEG:(NSData *)artworkJPEG
        forChromecast:(BOOL)forChromecast;
- (BOOL)startDirectFileWithPath:(NSString *)path
                       mimeType:(NSString *)mimeType
                   externalSubs:(NSArray<LPSubCue *> *)extSubs
                externalSubName:(NSString *)extName
                externalSubLang:(NSString *)extLang
            externalSubsEnabled:(BOOL)extEnabled
                    subDelaySec:(double)subDelay
                    artworkJPEG:(NSData *)artworkJPEG;
- (BOOL)startCastPhotoJPEG:(NSData *)jpeg title:(NSString *)title;
- (NSURL *)updateCastPhotoJPEG:(NSData *)jpeg title:(NSString *)title;
- (BOOL)startWithPhotoCGImage:(CGImageRef)cg title:(NSString *)title;
- (NSURL *)updatePhotoCGImage:(CGImageRef)cg title:(NSString *)title;
- (NSURL *)updateExternalSubs:(NSArray<LPSubCue *> *)extSubs
                         name:(NSString *)extName
                         lang:(NSString *)extLang
                      enabled:(BOOL)extEnabled
                     delaySec:(double)delay;
- (NSURL *)updateSubDelaySec:(double)delay;
- (NSArray<NSDictionary *> *)castSubtitleTracks;
- (NSArray<NSNumber *> *)defaultCastSubtitleTrackIDs;
- (void)stop;
- (NSData *)buildSegmentAtIndex:(NSUInteger)idx;
- (NSData *)buildAudioSegmentAtIndex:(NSUInteger)idx trackIndex:(NSUInteger)aIdx;
- (NSData *)buildIFrameAtIndex:(NSUInteger)idx;
- (NSData *)buildVttForTrack:(NSUInteger)tIdx segment:(NSUInteger)segIdx;
- (NSData *)buildFullVttForTrack:(NSUInteger)tIdx;
- (void)prefetchSegmentAtIndex:(NSUInteger)idx;
- (void)prefetchAudioSegmentAtIndex:(NSUInteger)idx trackIndex:(NSUInteger)aIdx;
- (void)handleClient:(int)cfd;
@end

@implementation LPHlsServer {
    int _fd;
    const uint8_t *_bytes;
    size_t _fileLen;
    uint64_t _demux;
    uint8_t *_scratch;
    size_t _scratchCap;
    int64_t _durNs;
    LPMediaTrackInfo *_vTrack;
    LPMediaTrackInfo *_aTrack;
    CMVideoFormatDescriptionRef _vFmt;
    CMAudioFormatDescriptionRef _aFmt;
    CMAudioFormatDescriptionRef _srcAudioFmt;
    BOOL _transcodeAudio;

    // Direct file HTTP Range mode & Chromecast JPEG photo mode
    BOOL _forChromecast;
    BOOL _directFileMode;
    int _directFd;
    uint64_t _directFileSize;
    NSString *_directMimeType;
    NSString *_directExt;
    BOOL _castPhotoMode;
    NSData *_castPhotoJPEG;

    // Multi-track demuxed HLS audio (used when file has >1 audio tracks)
    BOOL _demuxedAudio;
    NSMutableArray<LPHlsAudioTrack *> *_audioTracks;
    NSMutableArray<NSData *> *_audioPlaylists;
    NSMutableDictionary<NSNumber *, NSData *> *_audCache;
    NSMutableArray<NSNumber *> *_audOrder;

    // AVURLAsset passthrough mode (used for MP4/M4V/MOV with external WebVTT subs)
    BOOL _avAssetMode;
    AVURLAsset *_avAsset;
    AVAssetTrack *_avVTrack;
    AVAssetTrack *_avATrack;
    NSString *_title;
    NSData *_artworkJPEG;
    NSArray<LPChapter *> *_chapters;

    // HDR & frame rate signaling + WebVTT base clock alignment
    NSString *_vCodecStr;
    NSString *_aCodecStr;
    NSString *_videoRangeStr;
    double _frameRate;
    uint32_t _rw, _rh;
    uint64_t _bw;
    int _targetDur;
    int64_t _seg0Base90;
    BOOL _haveSeg0Base;

    // I-frame trick play (Apple TV scrub thumbnails)
    NSData *_iframeInitData;
    NSData *_iframesM3U8;
    NSMutableDictionary<NSNumber *, NSData *> *_iframeCache;
    NSMutableArray<NSNumber *> *_iframeOrder;

    // Photo / Slideshow AirPlay mode
    BOOL _photoMode;
    uint64_t _photoRev;
    NSData *_photoInitData;
    NSData *_photoSegData;

    int64_t *_segStartsNs;
    double *_segDursSec;
    NSUInteger _segCount;

    NSData *_initData;
    BOOL _initHasAudio;
    NSData *_masterM3U8;
    NSData *_castMasterM3U8;
    NSData *_indexM3U8;
    NSData *_castIndexM3U8;
    NSMutableArray<LPHlsSubTrack *> *_subTracks;
    NSMutableArray<NSData *> *_subPlaylists;
    double _subDelaySec;
    uint64_t _subRev;
    NSMutableDictionary<NSNumber *, NSData *> *_segCache;
    NSMutableArray<NSNumber *> *_segOrder;
    NSMutableDictionary<NSNumber *, NSData *> *_vttCache;
    NSMutableArray<NSNumber *> *_vttOrder;

    int _listenFd;
    uint16_t _port;
    NSString *_lanIP;
    NSString *_token;
    LPDemuxThread *_muxThread;
    dispatch_queue_t _acceptQueue;
    dispatch_queue_t _prefetchQueue;
    _Atomic BOOL _stopped;
}

- (instancetype)init {
    if ((self = [super init])) {
        _fd = -1;
        _directFd = -1;
        _listenFd = -1;
        _scratchCap = 2 * 1024 * 1024;
        _scratch = malloc(_scratchCap);
        _segCache = [NSMutableDictionary dictionaryWithCapacity:12];
        _segOrder = [NSMutableArray arrayWithCapacity:12];
        _audCache = [NSMutableDictionary dictionaryWithCapacity:24];
        _audOrder = [NSMutableArray arrayWithCapacity:24];
        _iframeCache = [NSMutableDictionary dictionaryWithCapacity:32];
        _iframeOrder = [NSMutableArray arrayWithCapacity:32];
        _vttCache = [NSMutableDictionary dictionaryWithCapacity:32];
        _vttOrder = [NSMutableArray arrayWithCapacity:32];
        _audioTracks = [NSMutableArray array];
        _audioPlaylists = [NSMutableArray array];
        _subTracks = [NSMutableArray array];
        _subPlaylists = [NSMutableArray array];
        _muxThread = [LPDemuxThread new];
        _acceptQueue = dispatch_queue_create("app.redroom.hls.accept", DISPATCH_QUEUE_SERIAL);
        _prefetchQueue = dispatch_queue_create("app.redroom.hls.prefetch", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)dealloc {
    [self stop];
    free(_scratch);
    free(_segStartsNs);
    free(_segDursSec);
}

- (NSString *)lanIP { return _lanIP; }
- (NSUInteger)subtitleTrackCount { return _subTracks.count; }
- (NSUInteger)audioTrackCount { return _demuxedAudio ? _audioTracks.count : (_aFmt ? 1 : 0); }
- (BOOL)hasTrickPlay { return _iframesM3U8.length > 0; }
- (BOOL)isPhotoMode { return _photoMode || _castPhotoMode; }
- (BOOL)isHlsMode { return !_directFileMode && !_castPhotoMode; }
- (NSString *)mediaContentType {
    if (_castPhotoMode) return LPS("image/jpeg");
    if (_directFileMode) return _directMimeType.length ? _directMimeType : LPS("video/mp4");
    return LPS("application/x-mpegurl");
}
- (NSURL *)mediaURL {
    if (!_token.length || !_lanIP.length) return _playlistURL;
    if (_castPhotoMode) return [NSURL URLWithString:LPFmt("http://%@:%u/%@/photo.jpg?p=%llu", _lanIP, _port, _token, _photoRev)];
    if (_directFileMode) {
        NSString *ext = _directExt.length ? _directExt : LPS("mp4");
        return [NSURL URLWithString:LPFmt("http://%@:%u/%@/media.%@", _lanIP, _port, _token, ext)];
    }
    return [NSURL URLWithString:LPFmt("http://%@:%u/%@/cast.m3u8", _lanIP, _port, _token)];
}
- (NSURL *)artworkURL {
    if (!_artworkJPEG.length || !_token.length || !_lanIP.length) return nil;
    return [NSURL URLWithString:LPFmt("http://%@:%u/%@/art.jpg", _lanIP, _port, _token)];
}

- (NSArray<NSDictionary *> *)castSubtitleTracks {
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    LPRunSync(_muxThread, ^{
        if (!self->_token.length || !self->_lanIP.length) return;
        for (NSUInteger k = 0; k < self->_subTracks.count; k++) {
            LPHlsSubTrack *st = self->_subTracks[k];
            NSString *url = LPFmt("http://%@:%u/%@/sub_%lu_full.vtt?v=%llu",
                                  self->_lanIP, self->_port, self->_token, (unsigned long)k, self->_subRev);
            NSString *bcp = nil;
            if (st.lang.length) FindSubLangByCode(st.lang, NULL, &bcp, NULL);
            NSString *lang = bcp.length ? bcp : (st.lang.length && ![st.lang isEqualToString:LPS("und")] ? st.lang : LPS("en"));
            [out addObject:@{
                LPS("trackId"): @((NSInteger)(k + 1)),
                LPS("type"): LPS("TEXT"),
                LPS("subtype"): LPS("SUBTITLES"),
                LPS("trackContentId"): url,
                LPS("trackContentType"): LPS("text/vtt"),
                LPS("name"): st.name.length ? st.name : LPS("Subtitles"),
                LPS("language"): lang,
            }];
        }
    });
    return out;
}

- (NSArray<NSNumber *> *)defaultCastSubtitleTrackIDs {
    NSMutableArray<NSNumber *> *ids = [NSMutableArray array];
    LPRunSync(_muxThread, ^{
        for (NSUInteger k = 0; k < self->_subTracks.count; k++) {
            if (self->_subTracks[k].isDefault) { [ids addObject:@((NSInteger)(k + 1))]; break; }
        }
    });
    return ids;
}

- (NSData *)buildFullVttForTrack:(NSUInteger)tIdx {
    if (tIdx >= _subTracks.count) return nil;
    __block NSData *result = nil;
    LPRunSync(_muxThread, ^{
        if (atomic_load(&self->_stopped)) return;
        LPHlsSubTrack *st = self->_subTracks[tIdx];
        if (!st.isExternal && !st.cues.count && self->_bytes && self->_demux) {
            NSMutableArray<LPSubCue *> *all = [NSMutableArray array];
            uint64_t demux = self->_demux;
            redroom_media_seek(demux, self->_bytes, self->_fileLen, 0);
            LPMkvPacket pkt;
            while (redroom_media_next(demux, self->_bytes, self->_fileLen, &pkt, self->_scratch, self->_scratchCap)) {
                if (pkt.track_num != st.trackNum || !pkt.length) continue;
                const uint8_t *p = PacketPtr(&pkt, self->_bytes, self->_fileLen, self->_scratch, self->_scratchCap);
                if (!p) continue;
                NSString *txt = CleanSubtitleBytes(p, (size_t)pkt.length, st.isAss);
                if (!txt.length) continue;
                int64_t sMs = MAX((int64_t)0, pkt.pts_ns / 1000000LL);
                int64_t dMs = pkt.duration_ns > 0 ? (pkt.duration_ns / 1000000LL) : 3000LL;
                LPSubCue *cue = [LPSubCue new];
                cue.startMs = sMs; cue.endMs = sMs + dMs; cue.text = txt;
                [all addObject:cue];
            }
            st.cues = all;
        }
        int64_t endMs = MAX((int64_t)86400000LL, (self->_durNs / 1000000LL) + 60000LL);
        result = BuildWebVttData(st.cues ?: @[], 0, endMs, self->_subDelaySec, -1);
    });
    return result;
}

- (void)rebuildMasterAndSubPlaylistsLocked {
    [_subPlaylists removeAllObjects];
    for (NSUInteger k = 0; k < _subTracks.count; k++) {
        NSMutableString *sp = [NSMutableString stringWithCapacity:_segCount * 42 + 192];
        [sp appendFormat:LPS("#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:%d\n"
                             "#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n"), _targetDur];
        for (NSUInteger i = 0; i < _segCount; i++) {
            [sp appendFormat:LPS("#EXTINF:%.3f,\nsub_%lu_%lu.vtt?v=%llu\n"),
             _segDursSec[i], (unsigned long)k, (unsigned long)i, _subRev];
        }
        [sp appendString:LPS("#EXT-X-ENDLIST\n")];
        [_subPlaylists addObject:[sp dataUsingEncoding:NSUTF8StringEncoding]];
    }

    NSMutableString *master = [NSMutableString stringWithCapacity:768];
    [master appendString:LPS("#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n")];
    if (_demuxedAudio && _audioTracks.count > 1) {
        for (NSUInteger a = 0; a < _audioTracks.count; a++) {
            LPHlsAudioTrack *at = _audioTracks[a];
            [master appendFormat:LPS("#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aud\",NAME=\"%@\",LANGUAGE=\"%@\","
                                     "CHANNELS=\"%u\",DEFAULT=%s,AUTOSELECT=YES,URI=\"aud_%lu.m3u8\"\n"),
             EscapeM3U8Attr(at.name), EscapeM3U8Attr(at.lang), at.channels ?: 2,
             at.isDefault ? "YES" : "NO", (unsigned long)a];
        }
    }
    for (NSUInteger k = 0; k < _subTracks.count; k++) {
        LPHlsSubTrack *st = _subTracks[k];
        [master appendFormat:LPS("#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"subs\",NAME=\"%@\",LANGUAGE=\"%@\","
                                 "DEFAULT=%s,AUTOSELECT=YES,FORCED=NO,URI=\"sub_%lu.m3u8?v=%llu\"\n"),
         EscapeM3U8Attr(st.name), EscapeM3U8Attr(st.lang), st.isDefault ? "YES" : "NO", (unsigned long)k, _subRev];
    }
    NSString *codecs = _aCodecStr.length ? LPFmt("%@,%@", _vCodecStr, _aCodecStr) : _vCodecStr;
    [master appendFormat:LPS("#EXT-X-STREAM-INF:BANDWIDTH=%llu,RESOLUTION=%ux%u"), _bw, _rw, _rh];
    if (_frameRate >= 10.0 && _frameRate <= 120.5) [master appendFormat:LPS(",FRAME-RATE=%.3f"), _frameRate];
    if (_videoRangeStr.length) [master appendFormat:LPS(",VIDEO-RANGE=%@"), _videoRangeStr];
    [master appendFormat:LPS(",CODECS=\"%@\""), codecs];
    if (_demuxedAudio && _audioTracks.count > 1) [master appendString:LPS(",AUDIO=\"aud\"")];
    if (_subTracks.count > 0) [master appendString:LPS(",SUBTITLES=\"subs\"")];
    [master appendString:LPS("\nindex.m3u8\n")];
    if (_iframesM3U8.length > 0) {
        uint64_t ibw = MAX((uint64_t)250000ULL, _bw / 8);
        [master appendFormat:LPS("#EXT-X-I-FRAME-STREAM-INF:BANDWIDTH=%llu,RESOLUTION=%ux%u,CODECS=\"%@\""),
         ibw, _rw, _rh, _vCodecStr];
        if (_videoRangeStr.length) [master appendFormat:LPS(",VIDEO-RANGE=%@"), _videoRangeStr];
        [master appendString:LPS(",URI=\"iframes.m3u8\"\n")];
    }
    _masterM3U8 = [master dataUsingEncoding:NSUTF8StringEncoding];

    // Clean HLS master playlist for Google Cast (Shaka Player): no duplicate HLS subtitle group
    // (Cast loads subtitles cleanly via external WebVTT tracks in LOAD) and no Apple I-frame trick play.
    NSMutableString *cm = [NSMutableString stringWithCapacity:512];
    [cm appendString:LPS("#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n")];
    if (_demuxedAudio && _audioTracks.count > 1) {
        for (NSUInteger a = 0; a < _audioTracks.count; a++) {
            LPHlsAudioTrack *at = _audioTracks[a];
            [cm appendFormat:LPS("#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"aud\",NAME=\"%@\",LANGUAGE=\"%@\","
                                 "CHANNELS=\"%u\",DEFAULT=%s,AUTOSELECT=YES,URI=\"aud_%lu.m3u8\"\n"),
             EscapeM3U8Attr(at.name), EscapeM3U8Attr(at.lang), at.channels ?: 2,
             at.isDefault ? "YES" : "NO", (unsigned long)a];
        }
    }
    [cm appendFormat:LPS("#EXT-X-STREAM-INF:BANDWIDTH=%llu,RESOLUTION=%ux%u,CODECS=\"%@\""), _bw, _rw, _rh, codecs];
    if (_demuxedAudio && _audioTracks.count > 1) [cm appendString:LPS(",AUDIO=\"aud\"")];
    [cm appendString:LPS("\ncast_index.m3u8\n")];
    _castMasterM3U8 = [cm dataUsingEncoding:NSUTF8StringEncoding];
}

- (NSURL *)updateExternalSubs:(NSArray<LPSubCue *> *)extSubs
                         name:(NSString *)extName
                         lang:(NSString *)extLang
                      enabled:(BOOL)extEnabled
                     delaySec:(double)delay {
    __block NSURL *newURL = nil;
    LPRunSync(_muxThread, ^{
        if (atomic_load(&self->_stopped) || self->_photoMode || !self->_token.length) return;
        self->_subDelaySec = delay;
        self->_subRev++;
        [self->_vttCache removeAllObjects];
        [self->_vttOrder removeAllObjects];
        // Update or insert external subtitle rendition at index 0, keeping embedded MKV tracks intact.
        NSInteger extIdx = -1;
        for (NSUInteger i = 0; i < self->_subTracks.count; i++) {
            if (self->_subTracks[i].isExternal) { extIdx = (NSInteger)i; break; }
        }
        if (extSubs.count > 0) {
            LPHlsSubTrack *ext = (extIdx >= 0) ? self->_subTracks[(NSUInteger)extIdx] : [LPHlsSubTrack new];
            ext.isExternal = YES;
            ext.isDefault = extEnabled;
            ext.name = extName.length ? extName : LPS("External Subtitles");
            ext.lang = extLang.length ? extLang : LPS("en");
            ext.cues = extSubs;
            if (extIdx < 0) [self->_subTracks insertObject:ext atIndex:0];
            if (extEnabled) {
                for (LPHlsSubTrack *t in self->_subTracks) if (!t.isExternal) t.isDefault = NO;
            }
        } else if (extIdx >= 0) {
            [self->_subTracks removeObjectAtIndex:(NSUInteger)extIdx];
        }
        [self rebuildMasterAndSubPlaylistsLocked];
        newURL = [NSURL URLWithString:LPFmt("http://%@:%u/%@/master.m3u8?v=%llu",
                                            self->_lanIP, self->_port, self->_token, self->_subRev)];
    });
    return newURL;
}

- (NSURL *)updateSubDelaySec:(double)delay {
    __block NSURL *newURL = nil;
    LPRunSync(_muxThread, ^{
        if (atomic_load(&self->_stopped) || self->_photoMode || !self->_token.length) return;
        self->_subDelaySec = delay;
        self->_subRev++;
        [self->_vttCache removeAllObjects];
        [self->_vttOrder removeAllObjects];
        [self rebuildMasterAndSubPlaylistsLocked];
        newURL = [NSURL URLWithString:LPFmt("http://%@:%u/%@/master.m3u8?v=%llu",
                                            self->_lanIP, self->_port, self->_token, self->_subRev)];
    });
    return newURL;
}

- (void)prefetchSegmentAtIndex:(NSUInteger)idx {
    if (idx >= _segCount || atomic_load(&_stopped)) return;
    __weak LPHlsServer *weakSelf = self;
    dispatch_async(_prefetchQueue, ^{
        LPHlsServer *s = weakSelf;
        if (!s || atomic_load(&s->_stopped)) return;
        [s buildSegmentAtIndex:idx];
    });
}

- (void)prefetchAudioSegmentAtIndex:(NSUInteger)idx trackIndex:(NSUInteger)aIdx {
    if (idx >= _segCount || aIdx >= _audioTracks.count || atomic_load(&_stopped)) return;
    __weak LPHlsServer *weakSelf = self;
    dispatch_async(_prefetchQueue, ^{
        LPHlsServer *s = weakSelf;
        if (!s || atomic_load(&s->_stopped)) return;
        [s buildAudioSegmentAtIndex:idx trackIndex:aIdx];
    });
}

static BOOL SampleBufferIsSync(CMSampleBufferRef sb) {
    CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    if (!att || CFArrayGetCount(att) == 0) return YES;
    CFDictionaryRef d = (CFDictionaryRef)CFArrayGetValueAtIndex(att, 0);
    return !d || CFDictionaryGetValue(d, kCMSampleAttachmentKey_NotSync) != kCFBooleanTrue;
}

- (NSData *)buildAVAssetSegmentAtIndex:(NSUInteger)idx {
    int64_t startNs = _segStartsNs[idx];
    BOOL isLast = (idx + 1 >= _segCount);
    int64_t endNs = isLast ? (_durNs + 10000000000LL) : _segStartsNs[idx + 1];

    NSError *err = nil;
    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:_avAsset error:&err];
    if (!reader) return nil;
    int64_t readStartNs = MAX((int64_t)0, startNs - 100000000LL);
    int64_t readDurNs = isLast ? (_durNs - readStartNs + 10000000000LL) : ((endNs - readStartNs) + 12000000000LL);
    reader.timeRange = CMTimeRangeMake(CMTimeMake(readStartNs, 1000000000), CMTimeMake(MAX((int64_t)1000000000LL, readDurNs), 1000000000));

    AVAssetReaderTrackOutput *vOut = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:_avVTrack outputSettings:nil];
    vOut.alwaysCopiesSampleData = NO;
    if (![reader canAddOutput:vOut]) return nil;
    [reader addOutput:vOut];

    AVAssetReaderTrackOutput *aOut = nil;
    if (_avATrack) {
        NSDictionary *aReadOpts = nil;
        if (_transcodeAudio) {
            AudioChannelLayout acl = { .mChannelLayoutTag = kAudioChannelLayoutTag_Stereo };
            aReadOpts = @{
                AVFormatIDKey: @(kAudioFormatLinearPCM),
                AVSampleRateKey: @48000,
                AVNumberOfChannelsKey: @2,
                AVChannelLayoutKey: [NSData dataWithBytes:&acl length:sizeof(acl)],
                AVLinearPCMBitDepthKey: @32,
                AVLinearPCMIsFloatKey: @YES,
                AVLinearPCMIsBigEndianKey: @NO,
                AVLinearPCMIsNonInterleaved: @NO,
            };
        }
        aOut = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:_avATrack outputSettings:aReadOpts];
        aOut.alwaysCopiesSampleData = NO;
        if ([reader canAddOutput:aOut]) [reader addOutput:aOut]; else aOut = nil;
    }
    if (![reader startReading]) return nil;

    // Collect keyframe-aligned video buffers [firstSync >= startNs, firstSync >= endNs)
    NSMutableArray *vBufs = [NSMutableArray arrayWithCapacity:256];
    BOOL sawStart = NO;
    int64_t firstPtsNs = -1, cutPtsNs = endNs;
    for (;;) {
        CMSampleBufferRef sb = [vOut copyNextSampleBuffer];
        if (!sb) break;
        CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
        int64_t ptsNs = CMTIME_IS_NUMERIC(pts) ? (int64_t)llround(CMTimeGetSeconds(pts) * 1e9) : 0;
        BOOL isSync = SampleBufferIsSync(sb);
        if (!sawStart) {
            if (isSync && (idx == 0 || ptsNs >= startNs - 10000000LL)) {
                sawStart = YES;
                firstPtsNs = ptsNs;
                [vBufs addObject:(__bridge_transfer id)sb];
            } else {
                CFRelease(sb);
            }
        } else {
            if (!isLast && isSync && ptsNs >= endNs - 10000000LL) {
                cutPtsNs = ptsNs;
                CFRelease(sb);
                break;
            }
            [vBufs addObject:(__bridge_transfer id)sb];
        }
    }

    NSMutableArray *aBufs = [NSMutableArray arrayWithCapacity:512];
    if (aOut && vBufs.count > 0) {
        if (_transcodeAudio) {
            // Decode to 48kHz stereo Float32 PCM, encode to AAC-LC in memory, then feed as passthrough
            // (AVAssetWriter MPEG4AppleHLS requires both video & audio inputs to be passthrough).
            NSMutableData *pcmBuf = [NSMutableData dataWithCapacity:48000 * 8 * 8];
            int64_t aMinNs = MAX((int64_t)0, (firstPtsNs >= 0 ? firstPtsNs : startNs) - 80000000LL);
            int64_t aMaxNs = cutPtsNs + 40000000LL;
            int64_t firstPcmNs = -1;
            for (;;) {
                CMSampleBufferRef sb = [aOut copyNextSampleBuffer];
                if (!sb) break;
                CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
                int64_t ptsNs = CMTIME_IS_NUMERIC(pts) ? (int64_t)llround(CMTimeGetSeconds(pts) * 1e9) : 0;
                if (ptsNs < aMinNs) { CFRelease(sb); continue; }
                if (!isLast && ptsNs >= aMaxNs) { CFRelease(sb); break; }
                CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
                if (bb) {
                    size_t blen = CMBlockBufferGetDataLength(bb);
                    if (blen > 0) {
                        if (firstPcmNs < 0) firstPcmNs = ptsNs;
                        NSUInteger oldLen = pcmBuf.length;
                        [pcmBuf increaseLengthBy:blen];
                        CMBlockBufferCopyDataBytes(bb, 0, blen, (uint8_t *)pcmBuf.mutableBytes + oldLen);
                    }
                }
                CFRelease(sb);
            }
            if (pcmBuf.length >= 1024 * 8 && _aFmt) {
                int64_t targetStart = (idx > 0 && firstPtsNs >= 0) ? firstPtsNs : 0;
                int64_t firstAacNs = firstPcmNs >= 0 ? firstPcmNs : targetStart;
                NSArray<NSData *> *aacPkts = EncodeFloat32StereoPCMToAAC(pcmBuf.bytes, pcmBuf.length,
                                                                         firstPcmNs >= 0 ? firstPcmNs : 0,
                                                                         targetStart, cutPtsNs, isLast, &firstAacNs);
                int64_t base90 = (int64_t)llround((double)firstAacNs * 90000.0 / 1e9);
                for (NSUInteger i = 0; i < aacPkts.count; i++) {
                    NSData *ad = aacPkts[i];
                    CMBlockBufferRef bb = NULL;
                    if (ad.length > 0 && CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, ad.length,
                            kCFAllocatorDefault, NULL, 0, ad.length, 0, &bb) == noErr && bb) {
                        CMBlockBufferReplaceDataBytes(ad.bytes, bb, 0, ad.length);
                        AudioStreamPacketDescription aspd = {0, 0, (UInt32)ad.length};
                        int64_t pts90 = base90 + (int64_t)llround((double)i * 1024.0 * 90000.0 / 48000.0);
                        CMSampleBufferRef sb = NULL;
                        if (CMAudioSampleBufferCreateReadyWithPacketDescriptions(kCFAllocatorDefault, bb, _aFmt, 1,
                                CMTimeMake(pts90, 90000), &aspd, &sb) == noErr && sb) {
                            [aBufs addObject:(__bridge_transfer id)sb];
                        }
                        CFRelease(bb);
                    }
                }
            }
        } else {
            int64_t aMinNs = (firstPtsNs >= 0 ? firstPtsNs : startNs) - 40000000LL;
            for (;;) {
                CMSampleBufferRef sb = [aOut copyNextSampleBuffer];
                if (!sb) break;
                CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
                int64_t ptsNs = CMTIME_IS_NUMERIC(pts) ? (int64_t)llround(CMTimeGetSeconds(pts) * 1e9) : 0;
                if (ptsNs < aMinNs) { CFRelease(sb); continue; }
                if (!isLast && ptsNs >= cutPtsNs) { CFRelease(sb); break; }
                [aBufs addObject:(__bridge_transfer id)sb];
            }
        }
    }
    [reader cancelReading];
    if (!vBufs.count) return nil;

    AVAssetWriter *writer = [[AVAssetWriter alloc] initWithContentType:UTTypeMPEG4Movie];
    writer.outputFileTypeProfile = AVFileTypeProfileMPEG4AppleHLS;
    writer.preferredOutputSegmentInterval = kCMTimeIndefinite;
    writer.metadata = BuildWriterMetadata(_title, _artworkJPEG);
    LPHlsSegCollector *col = [LPHlsSegCollector new];
    writer.delegate = col;

    AVAssetWriterInput *vIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                 outputSettings:nil sourceFormatHint:_vFmt];
    vIn.expectsMediaDataInRealTime = NO;
    vIn.transform = _avVTrack.preferredTransform;
    if (![writer canAddInput:vIn]) return nil;
    [writer addInput:vIn];

    AVAssetWriterInput *aIn = nil;
    if (_aFmt && aBufs.count > 0) {
        aIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
                                                 outputSettings:nil sourceFormatHint:_aFmt];
        aIn.expectsMediaDataInRealTime = NO;
        if ([writer canAddInput:aIn]) [writer addInput:aIn]; else aIn = nil;
    }
    if (![writer startWriting]) return nil;

    if (idx == 0 && !_haveSeg0Base && firstPtsNs >= 0) {
        _seg0Base90 = (int64_t)llround((double)firstPtsNs * 90000.0 / 1e9);
        _haveSeg0Base = YES;
    }

    CMTime sess = CMSampleBufferGetDecodeTimeStamp((__bridge CMSampleBufferRef)vBufs[0]);
    if (!CMTIME_IS_NUMERIC(sess)) sess = CMSampleBufferGetPresentationTimeStamp((__bridge CMSampleBufferRef)vBufs[0]);
    if (aIn && aBufs.count > 0) {
        CMTime a0 = CMSampleBufferGetPresentationTimeStamp((__bridge CMSampleBufferRef)aBufs[0]);
        if (CMTIME_IS_NUMERIC(a0) && CMTimeCompare(a0, sess) < 0) sess = a0;
    }
    [writer startSessionAtSourceTime:sess];

    NSUInteger vi = 0, ai = 0;
    BOOL vDone = NO, aDone = (aIn == nil || aBufs.count == 0);
    while (writer.status == AVAssetWriterStatusWriting && (!vDone || !aDone)) {
        BOOL progressed = NO;
        if (!vDone && vIn.isReadyForMoreMediaData) {
            [vIn appendSampleBuffer:(__bridge CMSampleBufferRef)vBufs[vi++]];
            progressed = YES;
            if (vi >= vBufs.count) { [vIn markAsFinished]; vDone = YES; }
        }
        if (!aDone && aIn.isReadyForMoreMediaData) {
            [aIn appendSampleBuffer:(__bridge CMSampleBufferRef)aBufs[ai++]];
            progressed = YES;
            if (ai >= aBufs.count) { [aIn markAsFinished]; aDone = YES; }
        }
        if (!progressed) usleep(100);
    }
    if (!vDone) [vIn markAsFinished];
    if (aIn && !aDone) [aIn markAsFinished];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);

    if (writer.status == AVAssetWriterStatusCompleted && col.mediaData.length > 0) {
        PatchMoofSequenceNumber(col.mediaData, (uint32_t)(idx + 1));
        if (!_initData && col.headerData.length > 0) {
            _initData = col.headerData;
            _initHasAudio = (aIn != nil);
        }
        return col.mediaData;
    }
    return nil;
}

- (NSData *)buildSegmentAtIndex:(NSUInteger)idx {
    if (idx >= _segCount) return nil;
    __block NSData *result = nil;
    LPRunSync(_muxThread, ^{
        if (atomic_load(&self->_stopped)) return;
        NSNumber *key = @(idx);
        NSData *cached = self->_segCache[key];
        if (cached) { result = cached; return; }

        @autoreleasepool {
            if (self->_avAssetMode) {
                result = [self buildAVAssetSegmentAtIndex:idx];
                if (result.length > 0) {
                    self->_segCache[key] = result;
                    [self->_segOrder addObject:key];
                    while (self->_segOrder.count > 10) {
                        NSNumber *evict = self->_segOrder.firstObject;
                        [self->_segOrder removeObjectAtIndex:0];
                        [self->_segCache removeObjectForKey:evict];
                    }
                }
                return;
            }
            if (!self->_bytes || !self->_demux) return;
            uint64_t demux = self->_demux;
            int64_t startNs = self->_segStartsNs[idx];
            BOOL isLast = (idx + 1 >= self->_segCount);
            int64_t endNs = isLast ? (self->_durNs + 10000000000LL) : self->_segStartsNs[idx + 1];

            int64_t seekTarget = (idx > 0 && startNs > 350000000LL) ? (startNs - 350000000LL) : 0;
            int64_t landed = redroom_media_seek(demux, self->_bytes, self->_fileLen, seekTarget);
            size_t vCap = 256, vCount = 0;
            size_t aCap = 512, aCount = 0;
            LPHlsRawPkt *vPkts = malloc(vCap * sizeof(LPHlsRawPkt));
            LPHlsRawPkt *aPkts = malloc(aCap * sizeof(LPHlsRawPkt));
            NSMutableArray<NSData *> *ownedScratch = [NSMutableArray array];

            LPMkvPacket pkt;
            BOOL sawFirstKey = NO;
            BOOL sawEndKey = NO;
            int64_t cutPtsNs = endNs;
            int64_t firstVPtsNs = -1;
            int64_t preRollNs = self->_transcodeAudio ? 80000000LL : 0;

            while (redroom_media_next(demux, self->_bytes, self->_fileLen, &pkt, self->_scratch, self->_scratchCap)) {
                const uint8_t *p = PacketPtr(&pkt, self->_bytes, self->_fileLen, self->_scratch, self->_scratchCap);
                if (!pkt.length || !p) continue;
                BOOL isKey = (pkt.flags & 1) != 0;
                BOOL isScratch = (pkt.offset == 0 && pkt.length > 0 && p == self->_scratch);
                const uint8_t *keepPtr = p;
                if (isScratch) {
                    NSData *copy = [NSData dataWithBytes:p length:(size_t)pkt.length];
                    [ownedScratch addObject:copy];
                    keepPtr = copy.bytes;
                }

                if (pkt.track_num == self->_vTrack.number) {
                    if (sawEndKey) {
                        if (pkt.pts_ns >= cutPtsNs + 350000000LL) break;
                        continue;
                    }
                    if (!sawFirstKey) {
                        if (!isKey) continue;
                        if (idx > 0 && pkt.pts_ns < startNs - 20000000LL) continue;
                        sawFirstKey = YES;
                        firstVPtsNs = MAX((int64_t)0, pkt.pts_ns);
                    } else if (!isLast && isKey && pkt.pts_ns >= endNs - 20000000LL) {
                        cutPtsNs = pkt.pts_ns;
                        sawEndKey = YES;
                        if (self->_demuxedAudio || !self->_aTrack || !self->_aFmt) break;
                        continue;
                    }
                    if (vCount >= vCap) { vCap *= 2; vPkts = realloc(vPkts, vCap * sizeof(LPHlsRawPkt)); }
                    vPkts[vCount++] = (LPHlsRawPkt){ keepPtr, (size_t)pkt.length, MAX((int64_t)0, pkt.pts_ns), pkt.duration_ns, isKey };
                } else if (!self->_demuxedAudio && self->_aTrack && self->_aFmt && pkt.track_num == self->_aTrack.number) {
                    int64_t ap = MAX((int64_t)0, pkt.pts_ns);
                    if (sawEndKey && ap >= cutPtsNs + (self->_transcodeAudio ? 60000000LL : 0)) {
                        if (ap >= cutPtsNs + 350000000LL) break;
                        continue;
                    }
                    int64_t roughFloor = (idx > 0) ? MAX((int64_t)0, startNs - 350000000LL) : 0;
                    if (ap < roughFloor) continue;
                    if (aCount >= aCap) { aCap *= 2; aPkts = realloc(aPkts, aCap * sizeof(LPHlsRawPkt)); }
                    aPkts[aCount++] = (LPHlsRawPkt){ keepPtr, (size_t)pkt.length, ap, pkt.duration_ns, YES };
                }
            }

            // Trim audio packets to exact [firstVPtsNs - preRollNs, cutPtsNs + postRoll) so consecutive segments
            // partition every audio frame with zero gaps and zero overlaps.
            if (aCount > 0 && firstVPtsNs >= 0) {
                int64_t lo = (idx > 0) ? MAX((int64_t)0, firstVPtsNs - preRollNs) : 0;
                int64_t hi = self->_transcodeAudio ? (cutPtsNs + 40000000LL) : cutPtsNs;
                size_t kept = 0;
                for (size_t i = 0; i < aCount; i++) {
                    if (aPkts[i].ptsNs < lo) continue;
                    if (!isLast && aPkts[i].ptsNs >= hi) continue;
                    aPkts[kept++] = aPkts[i];
                }
                aCount = kept;
            }

            if (vCount > 0) {
                int64_t *vSorted = malloc(vCount * sizeof(int64_t));
                for (size_t i = 0; i < vCount; i++) vSorted[i] = vPkts[i].ptsNs;
                qsort(vSorted, vCount, sizeof(int64_t), CompareI64);
                int64_t maxLagNs = 0;
                for (size_t i = 0; i < vCount; i++) {
                    int64_t lag = vSorted[i] - vPkts[i].ptsNs;
                    if (lag > maxLagNs) maxLagNs = lag;
                }
                if (idx == 0 && !self->_haveSeg0Base) {
                    self->_seg0Base90 = (int64_t)llround((double)(vSorted[0] + kHlsBaseOffsetNs) * 90000.0 / 1e9);
                    self->_haveSeg0Base = YES;
                    if (self->_frameRate < 10.0 && vCount >= 8 && vSorted[vCount - 1] > vSorted[0]) {
                        double est = (double)(vCount - 1) / ((double)(vSorted[vCount - 1] - vSorted[0]) / 1e9);
                        if (est >= 10.0 && est <= 120.5) self->_frameRate = est;
                    }
                }

                NSArray<NSData *> *aacPkts = nil;
                int64_t aacStartNs = aCount > 0 ? aPkts[0].ptsNs : (firstVPtsNs >= 0 ? firstVPtsNs : landed);
                if (!self->_demuxedAudio && self->_transcodeAudio && aCount > 0) {
                    int64_t targetStart = (idx > 0 && firstVPtsNs >= 0) ? firstVPtsNs : 0;
                    aacPkts = TranscodeAudioSliceToAAC(self->_srcAudioFmt, aPkts, aCount,
                                                       (int64_t)self->_aTrack.codecDelayNs,
                                                       targetStart, cutPtsNs, isLast, &aacStartNs);
                }

                AVAssetWriter *writer = [[AVAssetWriter alloc] initWithContentType:UTTypeMPEG4Movie];
                writer.outputFileTypeProfile = AVFileTypeProfileMPEG4AppleHLS;
                writer.preferredOutputSegmentInterval = kCMTimeIndefinite;
                writer.movieTimeScale = 90000;
                writer.metadata = BuildWriterMetadata(self->_title, self->_artworkJPEG);
                LPHlsSegCollector *col = [LPHlsSegCollector new];
                writer.delegate = col;

                AVAssetWriterInput *vIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                             outputSettings:nil sourceFormatHint:self->_vFmt];
                vIn.expectsMediaDataInRealTime = NO;
                vIn.mediaTimeScale = 90000;
                BOOL addedV = [writer canAddInput:vIn];
                if (addedV) [writer addInput:vIn];

                AVAssetWriterInput *aIn = nil;
                BOOL useAudio = !self->_demuxedAudio && self->_aFmt && (self->_transcodeAudio ? (aacPkts.count > 0) : (aCount > 0));
                if (useAudio) {
                    aIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
                                                             outputSettings:nil sourceFormatHint:self->_aFmt];
                    aIn.expectsMediaDataInRealTime = NO;
                    if ([writer canAddInput:aIn]) [writer addInput:aIn]; else aIn = nil;
                }

                if (addedV && [writer startWriting]) {
                    // Add universal +1.0s base offset so B-frame DTS is strictly positive even on seg_0!
                    int64_t sessNs = vSorted[0] - maxLagNs + kHlsBaseOffsetNs;
                    int64_t firstAudioNs = self->_transcodeAudio ? (aacStartNs + kHlsBaseOffsetNs) : (aCount > 0 ? (aPkts[0].ptsNs + kHlsBaseOffsetNs) : sessNs);
                    if (aIn && firstAudioNs < sessNs) sessNs = firstAudioNs;
                    if (sessNs < 0) sessNs = 0;
                    [writer startSessionAtSourceTime:CMTimeMake((int64_t)llround((double)sessNs * 90000.0 / 1e9), 90000)];

                    size_t vi = 0, ai = 0;
                    size_t aTotal = aIn ? (self->_transcodeAudio ? aacPkts.count : aCount) : 0;
                    BOOL vDone = (vCount == 0), aDone = (aIn == nil || aTotal == 0);
                    int64_t lastVDts90 = INT64_MIN, lastAPts90 = INT64_MIN;
                    int64_t aacBase90 = (int64_t)llround((double)(aacStartNs + kHlsBaseOffsetNs) * 90000.0 / 1e9);

                    while (writer.status == AVAssetWriterStatusWriting && (!vDone || !aDone)) {
                        BOOL progressed = NO;
                        if (!vDone && vIn.isReadyForMoreMediaData) {
                            int64_t dtsNs = vSorted[vi] - maxLagNs + kHlsBaseOffsetNs;
                            int64_t ptsNs = vPkts[vi].ptsNs + kHlsBaseOffsetNs;
                            if (dtsNs < 0) dtsNs = 0;
                            if (ptsNs < dtsNs) ptsNs = dtsNs;
                            int64_t dts90 = (int64_t)llround((double)dtsNs * 90000.0 / 1e9);
                            if (lastVDts90 != INT64_MIN && dts90 <= lastVDts90) dts90 = lastVDts90 + 1;
                            lastVDts90 = dts90;
                            int64_t pts90 = (int64_t)llround((double)ptsNs * 90000.0 / 1e9);
                            if (pts90 < dts90) pts90 = dts90;
                            int64_t dur90 = 0;
                            if (vi + 1 < vCount && vSorted[vi + 1] > vSorted[vi])
                                dur90 = (int64_t)llround((double)(vSorted[vi + 1] - vSorted[vi]) * 90000.0 / 1e9);
                            else if (!isLast && cutPtsNs > vSorted[vi])
                                dur90 = MAX((int64_t)1, (int64_t)llround((double)(cutPtsNs - vSorted[vi]) * 90000.0 / 1e9));
                            else if (vPkts[vi].durNs > 0)
                                dur90 = (int64_t)llround((double)vPkts[vi].durNs * 90000.0 / 1e9);
                            else if (self->_vTrack.defaultDurationNs > 0)
                                dur90 = (int64_t)llround((double)self->_vTrack.defaultDurationNs * 90000.0 / 1e9);

                            CMBlockBufferRef bb = NULL;
                            if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, vPkts[vi].length,
                                    kCFAllocatorDefault, NULL, 0, vPkts[vi].length, 0, &bb) == noErr && bb) {
                                CMBlockBufferReplaceDataBytes(vPkts[vi].bytes, bb, 0, vPkts[vi].length);
                                CMSampleTimingInfo ti = {
                                    .duration = dur90 > 0 ? CMTimeMake(dur90, 90000) : kCMTimeInvalid,
                                    .presentationTimeStamp = CMTimeMake(pts90, 90000),
                                    .decodeTimeStamp = maxLagNs > 0 ? CMTimeMake(dts90, 90000) : kCMTimeInvalid,
                                };
                                size_t sz = vPkts[vi].length;
                                CMSampleBufferRef sb = NULL;
                                if (CMSampleBufferCreateReady(kCFAllocatorDefault, bb, self->_vFmt, 1, 1, &ti, 1, &sz, &sb) == noErr && sb) {
                                    if (!vPkts[vi].isKey) {
                                        CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sb, true);
                                        if (att && CFArrayGetCount(att) > 0)
                                            CFDictionarySetValue((CFMutableDictionaryRef)CFArrayGetValueAtIndex(att, 0),
                                                                 kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
                                    }
                                    [vIn appendSampleBuffer:sb];
                                    CFRelease(sb);
                                }
                                CFRelease(bb);
                            }
                            vi++;
                            progressed = YES;
                            if (vi >= vCount) { [vIn markAsFinished]; vDone = YES; }
                        }

                        if (!aDone && aIn.isReadyForMoreMediaData) {
                            const void *aBytes = NULL; size_t aLen = 0; int64_t pts90 = 0;
                            if (self->_transcodeAudio) {
                                NSData *ad = aacPkts[ai];
                                aBytes = ad.bytes; aLen = ad.length;
                                pts90 = aacBase90 + (int64_t)llround((double)ai * 1024.0 * 90000.0 / 48000.0);
                            } else {
                                aBytes = aPkts[ai].bytes; aLen = aPkts[ai].length;
                                pts90 = (int64_t)llround((double)(aPkts[ai].ptsNs + kHlsBaseOffsetNs) * 90000.0 / 1e9);
                            }
                            if (lastAPts90 != INT64_MIN && pts90 <= lastAPts90) pts90 = lastAPts90 + 1;
                            lastAPts90 = pts90;
                            CMBlockBufferRef bb = NULL;
                            if (aBytes && aLen > 0 && CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, aLen,
                                    kCFAllocatorDefault, NULL, 0, aLen, 0, &bb) == noErr && bb) {
                                CMBlockBufferReplaceDataBytes(aBytes, bb, 0, aLen);
                                AudioStreamPacketDescription aspd = {0, 0, (UInt32)aLen};
                                CMSampleBufferRef sb = NULL;
                                if (CMAudioSampleBufferCreateReadyWithPacketDescriptions(kCFAllocatorDefault, bb, self->_aFmt, 1,
                                        CMTimeMake(pts90, 90000), &aspd, &sb) == noErr && sb) {
                                    [aIn appendSampleBuffer:sb];
                                    CFRelease(sb);
                                }
                                CFRelease(bb);
                            }
                            ai++;
                            progressed = YES;
                            if (ai >= aTotal) { [aIn markAsFinished]; aDone = YES; }
                        }

                        if (!progressed) usleep(100);
                    }

                    if (!vDone) [vIn markAsFinished];
                    if (aIn && !aDone) [aIn markAsFinished];
                    dispatch_semaphore_t done = dispatch_semaphore_create(0);
                    [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
                    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);

                    if (writer.status == AVAssetWriterStatusCompleted && col.mediaData.length > 0) {
                        PatchMoofSequenceNumber(col.mediaData, (uint32_t)(idx + 1));
                        if (!self->_initData && col.headerData.length > 0) {
                            self->_initData = col.headerData;
                            self->_initHasAudio = (aIn != nil);
                        }
                        result = col.mediaData;
                        self->_segCache[key] = result;
                        [self->_segOrder addObject:key];
                        while (self->_segOrder.count > 16) {
                            NSNumber *evict = self->_segOrder.firstObject;
                            [self->_segOrder removeObjectAtIndex:0];
                            [self->_segCache removeObjectForKey:evict];
                        }
                    }
                }
                free(vSorted);
            }
            free(vPkts);
            free(aPkts);
        }
    });
    return result;
}

- (NSData *)buildAudioSegmentAtIndex:(NSUInteger)idx trackIndex:(NSUInteger)aIdx {
    if (idx >= _segCount || aIdx >= _audioTracks.count) return nil;
    __block NSData *result = nil;
    LPRunSync(_muxThread, ^{
        if (atomic_load(&self->_stopped) || !self->_bytes) return;
        NSNumber *key = @(((uint64_t)aIdx << 24) | (uint64_t)idx);
        NSData *cached = self->_audCache[key];
        if (cached) { result = cached; return; }

        @autoreleasepool {
            LPHlsAudioTrack *at = self->_audioTracks[aIdx];
            CMAudioFormatDescriptionRef fmt = [at fmt];
            if (!fmt || !self->_demux) return;
            uint64_t demux = self->_demux;
            int64_t startNs = self->_segStartsNs[idx];
            BOOL isLast = (idx + 1 >= self->_segCount);
            int64_t endNs = isLast ? (self->_durNs + 10000000000LL) : self->_segStartsNs[idx + 1];

            int64_t seekTarget = (idx > 0 && startNs > 350000000LL) ? (startNs - 350000000LL) : 0;
            redroom_media_seek(demux, self->_bytes, self->_fileLen, seekTarget);
            size_t aCap = 512, aCount = 0;
            LPHlsRawPkt *aPkts = malloc(aCap * sizeof(LPHlsRawPkt));
            NSMutableArray<NSData *> *ownedScratch = [NSMutableArray array];

            LPMkvPacket pkt;
            BOOL sawVStart = NO;
            BOOL sawVEnd = NO;
            int64_t firstVPtsNs = -1, cutPtsNs = endNs;
            int64_t preRollNs = at.transcode ? 80000000LL : 0;
            while (redroom_media_next(demux, self->_bytes, self->_fileLen, &pkt, self->_scratch, self->_scratchCap)) {
                const uint8_t *p = PacketPtr(&pkt, self->_bytes, self->_fileLen, self->_scratch, self->_scratchCap);
                if (!pkt.length || !p) continue;
                BOOL isKey = (pkt.flags & 1) != 0;
                if (pkt.track_num == self->_vTrack.number) {
                    if (sawVEnd) {
                        if (pkt.pts_ns >= cutPtsNs + 350000000LL) break;
                        continue;
                    }
                    if (!sawVStart) {
                        if (isKey && (idx == 0 || pkt.pts_ns >= startNs - 20000000LL)) {
                            sawVStart = YES;
                            firstVPtsNs = MAX((int64_t)0, pkt.pts_ns);
                        }
                    } else if (!isLast && isKey && pkt.pts_ns >= endNs - 20000000LL) {
                        cutPtsNs = pkt.pts_ns;
                        sawVEnd = YES;
                    }
                } else if (pkt.track_num == at.track.number) {
                    int64_t ap = MAX((int64_t)0, pkt.pts_ns);
                    if (sawVEnd && ap >= cutPtsNs + (at.transcode ? 60000000LL : 0)) {
                        if (ap >= cutPtsNs + 350000000LL) break;
                        continue;
                    }
                    int64_t roughFloor = (idx > 0) ? MAX((int64_t)0, startNs - 350000000LL) : 0;
                    if (ap < roughFloor) continue;
                    const uint8_t *keepPtr = p;
                    if (pkt.offset == 0 && pkt.length > 0 && p == self->_scratch) {
                        NSData *copy = [NSData dataWithBytes:p length:(size_t)pkt.length];
                        [ownedScratch addObject:copy];
                        keepPtr = copy.bytes;
                    }
                    if (aCount >= aCap) { aCap *= 2; aPkts = realloc(aPkts, aCap * sizeof(LPHlsRawPkt)); }
                    aPkts[aCount++] = (LPHlsRawPkt){ keepPtr, (size_t)pkt.length, ap, pkt.duration_ns, YES };
                }
            }
            if (aCount > 0 && firstVPtsNs >= 0) {
                int64_t lo = (idx > 0) ? MAX((int64_t)0, firstVPtsNs - preRollNs) : 0;
                int64_t hi = at.transcode ? (cutPtsNs + 40000000LL) : cutPtsNs;
                size_t kept = 0;
                for (size_t i = 0; i < aCount; i++) {
                    if (aPkts[i].ptsNs < lo) continue;
                    if (!isLast && aPkts[i].ptsNs >= hi) continue;
                    aPkts[kept++] = aPkts[i];
                }
                aCount = kept;
            }

            if (aCount > 0) {
                int64_t aacStartNs = aPkts[0].ptsNs;
                NSArray<NSData *> *aacPkts = at.transcode
                    ? TranscodeAudioSliceToAAC([at srcFmt], aPkts, aCount, (int64_t)at.track.codecDelayNs,
                                               (idx > 0 && firstVPtsNs >= 0) ? firstVPtsNs : 0, cutPtsNs, isLast, &aacStartNs)
                    : nil;
                size_t aTotal = at.transcode ? aacPkts.count : aCount;
                if (aTotal > 0) {
                    AVAssetWriter *writer = [[AVAssetWriter alloc] initWithContentType:UTTypeMPEG4Movie];
                    writer.outputFileTypeProfile = AVFileTypeProfileMPEG4AppleHLS;
                    writer.preferredOutputSegmentInterval = kCMTimeIndefinite;
                    writer.movieTimeScale = 90000;
                    LPHlsSegCollector *col = [LPHlsSegCollector new];
                    writer.delegate = col;
                    AVAssetWriterInput *aIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
                                                                                 outputSettings:nil sourceFormatHint:fmt];
                    aIn.expectsMediaDataInRealTime = NO;
                    if ([writer canAddInput:aIn]) {
                        [writer addInput:aIn];
                        if ([writer startWriting]) {
                            int64_t aacBase90 = (int64_t)llround((double)(aacStartNs + kHlsBaseOffsetNs) * 90000.0 / 1e9);
                            [writer startSessionAtSourceTime:CMTimeMake(aacBase90, 90000)];
                            int64_t lastPts90 = INT64_MIN;
                            for (size_t ai = 0; ai < aTotal && writer.status == AVAssetWriterStatusWriting; ai++) {
                                while (!aIn.isReadyForMoreMediaData && writer.status == AVAssetWriterStatusWriting) usleep(100);
                                const void *ab = at.transcode ? aacPkts[ai].bytes : aPkts[ai].bytes;
                                size_t alen = at.transcode ? aacPkts[ai].length : aPkts[ai].length;
                                int64_t pts90 = at.transcode
                                    ? (aacBase90 + (int64_t)llround((double)ai * 1024.0 * 90000.0 / 48000.0))
                                    : (int64_t)llround((double)(aPkts[ai].ptsNs + kHlsBaseOffsetNs) * 90000.0 / 1e9);
                                if (lastPts90 != INT64_MIN && pts90 <= lastPts90) pts90 = lastPts90 + 1;
                                lastPts90 = pts90;
                                CMBlockBufferRef bb = NULL;
                                if (ab && alen > 0 && CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, alen,
                                        kCFAllocatorDefault, NULL, 0, alen, 0, &bb) == noErr && bb) {
                                    CMBlockBufferReplaceDataBytes(ab, bb, 0, alen);
                                    AudioStreamPacketDescription aspd = {0, 0, (UInt32)alen};
                                    CMSampleBufferRef sb = NULL;
                                    if (CMAudioSampleBufferCreateReadyWithPacketDescriptions(kCFAllocatorDefault, bb, fmt, 1,
                                            CMTimeMake(pts90, 90000), &aspd, &sb) == noErr && sb) {
                                        [aIn appendSampleBuffer:sb];
                                        CFRelease(sb);
                                    }
                                    CFRelease(bb);
                                }
                            }
                            [aIn markAsFinished];
                            dispatch_semaphore_t done = dispatch_semaphore_create(0);
                            [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
                            dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
                            if (writer.status == AVAssetWriterStatusCompleted && col.mediaData.length > 0) {
                                PatchMoofSequenceNumber(col.mediaData, (uint32_t)(idx + 1));
                                if (!at.hdrData.length && col.headerData.length > 0) at.hdrData = col.headerData;
                                result = col.mediaData;
                                self->_audCache[key] = result;
                                [self->_audOrder addObject:key];
                                while (self->_audOrder.count > 28) {
                                    NSNumber *ev = self->_audOrder.firstObject;
                                    [self->_audOrder removeObjectAtIndex:0];
                                    [self->_audCache removeObjectForKey:ev];
                                }
                            }
                        }
                    }
                }
            }
            free(aPkts);
        }
    });
    return result;
}

- (NSData *)buildIFrameAtIndex:(NSUInteger)idx {
    if (idx >= _segCount) return nil;
    __block NSData *result = nil;
    LPRunSync(_muxThread, ^{
        if (atomic_load(&self->_stopped)) return;
        NSNumber *key = @(idx);
        NSData *cached = self->_iframeCache[key];
        if (cached) { result = cached; return; }

        @autoreleasepool {
            CMSampleBufferRef keySample = NULL;
            CMTime sess = kCMTimeZero;
            int64_t startNs = self->_segStartsNs[idx];
            int64_t dur90 = MAX((int64_t)9000, (int64_t)llround(self->_segDursSec[idx] * 90000.0));

            if (self->_avAssetMode && self->_avAsset && self->_avVTrack) {
                AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:self->_avAsset error:nil];
                if (reader) {
                    int64_t rStart = MAX((int64_t)0, startNs - 100000000LL);
                    reader.timeRange = CMTimeRangeMake(CMTimeMake(rStart, 1000000000), CMTimeMake(12000000000LL, 1000000000));
                    AVAssetReaderTrackOutput *vOut = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:self->_avVTrack outputSettings:nil];
                    vOut.alwaysCopiesSampleData = NO;
                    if ([reader canAddOutput:vOut]) {
                        [reader addOutput:vOut];
                        if ([reader startReading]) {
                            for (;;) {
                                CMSampleBufferRef sb = [vOut copyNextSampleBuffer];
                                if (!sb) break;
                                CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
                                int64_t ptsNs = CMTIME_IS_NUMERIC(pts) ? (int64_t)llround(CMTimeGetSeconds(pts) * 1e9) : 0;
                                if (SampleBufferIsSync(sb) && (idx == 0 || ptsNs >= startNs - 10000000LL)) {
                                    keySample = sb;
                                    sess = pts;
                                    break;
                                }
                                CFRelease(sb);
                            }
                            [reader cancelReading];
                        }
                    }
                }
            } else if (self->_bytes && self->_demux && self->_vFmt) {
                uint64_t demux = self->_demux;
                redroom_media_seek(demux, self->_bytes, self->_fileLen, startNs);
                LPMkvPacket pkt;
                while (redroom_media_next(demux, self->_bytes, self->_fileLen, &pkt, self->_scratch, self->_scratchCap)) {
                    if (pkt.track_num != self->_vTrack.number || !(pkt.flags & 1) || !pkt.length) continue;
                    if (idx > 0 && pkt.pts_ns < startNs - 20000000LL) continue;
                    const uint8_t *p = PacketPtr(&pkt, self->_bytes, self->_fileLen, self->_scratch, self->_scratchCap);
                    if (!p) continue;
                    CMBlockBufferRef bb = NULL;
                    if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, (size_t)pkt.length,
                            kCFAllocatorDefault, NULL, 0, (size_t)pkt.length, 0, &bb) == noErr && bb) {
                        CMBlockBufferReplaceDataBytes(p, bb, 0, (size_t)pkt.length);
                        int64_t pts90 = (int64_t)llround((double)(MAX((int64_t)0, pkt.pts_ns) + kHlsBaseOffsetNs) * 90000.0 / 1e9);
                        CMSampleTimingInfo ti = {
                            .duration = CMTimeMake(dur90, 90000),
                            .presentationTimeStamp = CMTimeMake(pts90, 90000),
                            .decodeTimeStamp = kCMTimeInvalid,
                        };
                        size_t sz = (size_t)pkt.length;
                        CMSampleBufferCreateReady(kCFAllocatorDefault, bb, self->_vFmt, 1, 1, &ti, 1, &sz, &keySample);
                        sess = CMTimeMake(pts90, 90000);
                        CFRelease(bb);
                    }
                    break;
                }
            }

            if (keySample) {
                AVAssetWriter *writer = [[AVAssetWriter alloc] initWithContentType:UTTypeMPEG4Movie];
                writer.outputFileTypeProfile = AVFileTypeProfileMPEG4AppleHLS;
                writer.preferredOutputSegmentInterval = kCMTimeIndefinite;
                if (!self->_avAssetMode) writer.movieTimeScale = 90000;
                LPHlsSegCollector *col = [LPHlsSegCollector new];
                writer.delegate = col;
                AVAssetWriterInput *vIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                             outputSettings:nil sourceFormatHint:self->_vFmt];
                vIn.expectsMediaDataInRealTime = NO;
                if (!self->_avAssetMode) vIn.mediaTimeScale = 90000;
                else if (self->_avVTrack) vIn.transform = self->_avVTrack.preferredTransform;
                if ([writer canAddInput:vIn]) {
                    [writer addInput:vIn];
                    if ([writer startWriting]) {
                        [writer startSessionAtSourceTime:sess];
                        while (!vIn.isReadyForMoreMediaData) usleep(100);
                        [vIn appendSampleBuffer:keySample];
                        [vIn markAsFinished];
                        dispatch_semaphore_t done = dispatch_semaphore_create(0);
                        [writer finishWritingWithCompletionHandler:^{ dispatch_semaphore_signal(done); }];
                        dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
                        if (writer.status == AVAssetWriterStatusCompleted && col.mediaData.length > 0) {
                            PatchMoofSequenceNumber(col.mediaData, (uint32_t)(idx + 1));
                            if (!self->_iframeInitData.length && col.headerData.length > 0) self->_iframeInitData = col.headerData;
                            result = col.mediaData;
                            self->_iframeCache[key] = result;
                            [self->_iframeOrder addObject:key];
                            while (self->_iframeOrder.count > 32) {
                                NSNumber *ev = self->_iframeOrder.firstObject;
                                [self->_iframeOrder removeObjectAtIndex:0];
                                [self->_iframeCache removeObjectForKey:ev];
                            }
                        }
                    }
                }
                CFRelease(keySample);
            }
        }
    });
    return result;
}

- (NSData *)buildVttForTrack:(NSUInteger)tIdx segment:(NSUInteger)segIdx {
    if (tIdx >= _subTracks.count || segIdx >= _segCount) return nil;
    __block NSData *result = nil;
    LPRunSync(_muxThread, ^{
        if (atomic_load(&self->_stopped)) return;
        NSNumber *key = @(((uint64_t)tIdx << 24) | (uint64_t)segIdx);
        NSData *cached = self->_vttCache[key];
        if (cached) { result = cached; return; }

        @autoreleasepool {
            LPHlsSubTrack *st = self->_subTracks[tIdx];
            int64_t startNs = self->_segStartsNs[segIdx];
            BOOL isLast = (segIdx + 1 >= self->_segCount);
            int64_t endNs = isLast ? (self->_durNs + 10000000000LL) : self->_segStartsNs[segIdx + 1];
            int64_t startMs = startNs / 1000000LL;
            int64_t endMs = endNs / 1000000LL;

            if (st.isExternal) {
                // External SRT starts at 00:00:00.000 -> map LOCAL:00:00:00.000 to exact video frame 0 MPEGTS!
                result = BuildWebVttData(st.cues ?: @[], startMs, endMs, self->_subDelaySec, self->_seg0Base90);
            } else if (self->_bytes && self->_demux) {
                NSMutableArray<LPSubCue *> *cues = [NSMutableArray array];
                uint64_t demux = self->_demux;
                int64_t seekNs = MAX((int64_t)0, startNs - 8000000000LL);
                redroom_media_seek(demux, self->_bytes, self->_fileLen, seekNs);
                LPMkvPacket pkt;
                while (redroom_media_next(demux, self->_bytes, self->_fileLen, &pkt, self->_scratch, self->_scratchCap)) {
                    if (!isLast && pkt.pts_ns >= endNs + 1000000000LL) break;
                    if (pkt.track_num != st.trackNum || !pkt.length) continue;
                    const uint8_t *p = PacketPtr(&pkt, self->_bytes, self->_fileLen, self->_scratch, self->_scratchCap);
                    if (!p) continue;
                    NSString *txt = CleanSubtitleBytes(p, (size_t)pkt.length, st.isAss);
                    if (!txt.length) continue;
                    int64_t sMs = MAX((int64_t)0, pkt.pts_ns / 1000000LL);
                    int64_t dMs = pkt.duration_ns > 0 ? (pkt.duration_ns / 1000000LL) : 3000LL;
                    if (sMs + dMs <= startMs || sMs >= endMs) continue;
                    LPSubCue *cue = [LPSubCue new];
                    cue.startMs = sMs; cue.endMs = sMs + dMs; cue.text = txt;
                    [cues addObject:cue];
                }
                result = BuildWebVttData(cues, startMs, endMs, self->_subDelaySec, kHlsBaseOffset90);
            }
            if (result) {
                self->_vttCache[key] = result;
                [self->_vttOrder addObject:key];
                while (self->_vttOrder.count > 48) {
                    NSNumber *ev = self->_vttOrder.firstObject;
                    [self->_vttOrder removeObjectAtIndex:0];
                    [self->_vttCache removeObjectForKey:ev];
                }
            }
        }
    });
    return result;
}

- (void)handleClient:(int)cfd {
    int one = 1;
    setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct timeval rto = {30, 0}, sto = {30, 0};
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &rto, sizeof(rto));
    setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &sto, sizeof(sto));

    char req[8192];
    size_t buffered = 0;

    for (int reqNum = 0; reqNum < 512 && !atomic_load(&_stopped); reqNum++) {
        char *hdrEnd = NULL;
        while (buffered < sizeof(req) - 1) {
            req[buffered] = '\0';
            hdrEnd = strstr(req, "\r\n\r\n");
            if (hdrEnd) break;
            ssize_t n = recv(cfd, req + buffered, sizeof(req) - 1 - buffered, 0);
            if (n <= 0) { close(cfd); return; }
            buffered += (size_t)n;
        }
        if (!hdrEnd) { close(cfd); return; }
        size_t reqLen = (size_t)(hdrEnd - req) + 4;
        *hdrEnd = '\0'; // terminate headers cleanly for parsing

        BOOL isOpt  = (strncmp(req, "OPTIONS ", 8) == 0);
        BOOL isHead = (strncmp(req, "HEAD ", 5) == 0);
        BOOL isGet  = (strncmp(req, "GET ", 4) == 0);
        if (isOpt) {
            // Echo Access-Control-Request-Headers if sent, and ALWAYS grant Private Network Access
            // (required by modern Chromium / Google TV CC1AD845 fetching http://<LAN-IP> from https://www.gstatic.com).
            char allowHdrs[512] = "Range, Content-Type, Origin, Accept, Cache-Control, If-None-Match";
            const char *acrh = strcasestr(req, "\r\nAccess-Control-Request-Headers:");
            if (acrh) {
                acrh += 33;
                while (*acrh == ' ' || *acrh == '\t') acrh++;
                const char *eol = strstr(acrh, "\r\n");
                size_t hlen = eol ? (size_t)(eol - acrh) : strlen(acrh);
                if (hlen > 0 && hlen < sizeof(allowHdrs) - 1) {
                    memcpy(allowHdrs, acrh, hlen);
                    allowHdrs[hlen] = '\0';
                }
            }
            if (_forChromecast || _directFileMode || _castPhotoMode) {
                const char *pna = strcasestr(req, "Access-Control-Request-Private-Network");
                LPCastLog([NSString stringWithFormat:@"HTTP OPTIONS (PNA=%s, reqHdrs=%s)", pna ? "yes" : "no", allowHdrs]);
            }
            char r[1024];
            int rl = snprintf(r, sizeof(r),
                "HTTP/1.1 204 No Content\r\n"
                "Access-Control-Allow-Origin: *\r\n"
                "Access-Control-Allow-Private-Network: true\r\n"
                "Access-Control-Allow-Methods: GET, HEAD, OPTIONS\r\n"
                "Access-Control-Allow-Headers: %s\r\n"
                "Access-Control-Expose-Headers: Content-Length, Content-Range, Accept-Ranges, Content-Type\r\n"
                "Access-Control-Max-Age: 86400\r\n"
                "Content-Length: 0\r\nConnection: keep-alive\r\n\r\n",
                allowHdrs);
            if (!SendAllBytes(cfd, r, (size_t)rl)) break;
            if (buffered > reqLen) { memmove(req, req + reqLen, buffered - reqLen); buffered -= reqLen; }
            else buffered = 0;
            continue;
        }
        if (!isGet && !isHead) {
            const char *r = "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
            SendAllBytes(cfd, r, strlen(r));
            close(cfd);
            return;
        }

        const char *pStart = req + (isHead ? 5 : 4);
        const char *pEnd = strchr(pStart, ' ');
        if (!pEnd || pEnd <= pStart) { close(cfd); return; }
        const char *ver = pEnd + 1;
        BOOL isHTTP11 = (strncmp(ver, "HTTP/1.1", 8) == 0);
        BOOL keepAlive = isHTTP11 && (strcasestr(req, "\r\nConnection: close") == NULL);

        NSString *urlPath = [[NSString alloc] initWithBytes:pStart length:(size_t)(pEnd - pStart) encoding:NSUTF8StringEncoding];
        NSRange qpos = [urlPath rangeOfString:LPS("?")];
        if (qpos.location != NSNotFound) urlPath = [urlPath substringToIndex:qpos.location];

        NSString *prefix = LPFmt("/%@/", _token);
        __block NSData *body = nil;
        const char *ctype = "application/octet-stream";
        BOOL streamDirectFile = NO;
        NSString *relForLog = urlPath;

        if ([urlPath hasPrefix:prefix]) {
            NSString *rel = [urlPath substringFromIndex:prefix.length];
            relForLog = rel;
            if (([rel isEqualToString:LPS("media")] || [rel hasPrefix:LPS("media.")]) && _directFileMode && _directFd >= 0) {
                streamDirectFile = YES;
                ctype = _directMimeType.length ? _directMimeType.UTF8String : "video/mp4";
            } else if ([rel isEqualToString:LPS("art.jpg")] && _artworkJPEG.length) {
                body = _artworkJPEG; ctype = "image/jpeg";
            } else if ([rel isEqualToString:LPS("photo.jpg")] && _castPhotoMode) {
                LPRunSync(_muxThread, ^{ body = self->_castPhotoJPEG; });
                ctype = "image/jpeg";
            } else if ([rel hasPrefix:LPS("sub_")] && [rel hasSuffix:LPS("_full.vtt")]) {
                NSInteger tIdx = [[rel substringWithRange:NSMakeRange(4, rel.length - 13)] integerValue];
                if (tIdx >= 0 && (NSUInteger)tIdx < _subTracks.count) {
                    body = [self buildFullVttForTrack:(NSUInteger)tIdx];
                    ctype = "text/vtt; charset=utf-8";
                }
            } else if ([rel isEqualToString:LPS("master.m3u8")]) {
                __block NSData *m = nil;
                LPRunSync(_muxThread, ^{ m = self->_masterM3U8; });
                body = m; ctype = "application/vnd.apple.mpegurl";
            } else if ([rel isEqualToString:LPS("cast.m3u8")]) {
                __block NSData *m = nil;
                LPRunSync(_muxThread, ^{ m = self->_castMasterM3U8 ?: self->_masterM3U8; });
                body = m; ctype = "application/x-mpegurl";
            } else if ([rel isEqualToString:LPS("cast_index.m3u8")]) {
                __block NSData *ix = nil;
                LPRunSync(_muxThread, ^{ ix = self->_castIndexM3U8 ?: self->_indexM3U8; });
                body = ix; ctype = "application/x-mpegurl";
            } else if ([rel isEqualToString:LPS("index.m3u8")]) {
                __block NSData *ix = nil;
                LPRunSync(_muxThread, ^{ ix = self->_indexM3U8; });
                body = ix; ctype = "application/vnd.apple.mpegurl";
            } else if ([rel isEqualToString:LPS("init.mp4")]) {
                if (_photoMode) {
                    LPRunSync(_muxThread, ^{ body = self->_photoInitData; });
                } else {
                    if (!_initData) [self buildSegmentAtIndex:0];
                    body = _initData;
                }
                ctype = "video/mp4";
            } else if ([rel isEqualToString:LPS("photo.m4s")] && _photoMode) {
                LPRunSync(_muxThread, ^{ body = self->_photoSegData; });
                ctype = "video/mp4";
            } else if ([rel isEqualToString:LPS("iframes.m3u8")]) {
                body = _iframesM3U8; ctype = "application/vnd.apple.mpegurl";
            } else if ([rel isEqualToString:LPS("iframe_init.mp4")]) {
                if (!_iframeInitData) [self buildIFrameAtIndex:0];
                body = _iframeInitData; ctype = "video/mp4";
            } else if ([rel hasPrefix:LPS("iframe_")] && [rel hasSuffix:LPS(".m4s")]) {
                NSInteger idx = [[rel substringWithRange:NSMakeRange(7, rel.length - 11)] integerValue];
                if (idx >= 0 && (NSUInteger)idx < _segCount) {
                    body = [self buildIFrameAtIndex:(NSUInteger)idx];
                    ctype = "video/mp4";
                }
            } else if ([rel hasPrefix:LPS("seg_")] && [rel hasSuffix:LPS(".m4s")]) {
                NSInteger idx = [[rel substringWithRange:NSMakeRange(4, rel.length - 8)] integerValue];
                if (idx >= 0 && (NSUInteger)idx < _segCount) {
                    body = [self buildSegmentAtIndex:(NSUInteger)idx];
                    ctype = "video/mp4";
                    if ((NSUInteger)idx + 1 < _segCount) [self prefetchSegmentAtIndex:(NSUInteger)idx + 1];
                    if ((NSUInteger)idx + 2 < _segCount) [self prefetchSegmentAtIndex:(NSUInteger)idx + 2];
                }
            } else if ([rel hasPrefix:LPS("aud_")] && [rel hasSuffix:LPS(".m3u8")]) {
                NSInteger aIdx = [[rel substringWithRange:NSMakeRange(4, rel.length - 9)] integerValue];
                if (aIdx >= 0 && (NSUInteger)aIdx < _audioPlaylists.count) {
                    body = _audioPlaylists[(NSUInteger)aIdx];
                    ctype = "application/vnd.apple.mpegurl";
                }
            } else if ([rel hasPrefix:LPS("aud_")] && [rel hasSuffix:LPS("_init.mp4")]) {
                NSInteger aIdx = [[rel substringWithRange:NSMakeRange(4, rel.length - 13)] integerValue];
                if (aIdx >= 0 && (NSUInteger)aIdx < _audioTracks.count) {
                    LPHlsAudioTrack *at = _audioTracks[(NSUInteger)aIdx];
                    if (!at.hdrData.length) [self buildAudioSegmentAtIndex:0 trackIndex:(NSUInteger)aIdx];
                    body = at.hdrData;
                    ctype = "audio/mp4";
                }
            } else if ([rel hasPrefix:LPS("aud_")] && [rel hasSuffix:LPS(".m4s")]) {
                NSString *mid = [rel substringWithRange:NSMakeRange(4, rel.length - 8)];
                NSRange us = [mid rangeOfString:LPS("_")];
                if (us.location != NSNotFound) {
                    NSInteger aIdx = [[mid substringToIndex:us.location] integerValue];
                    NSInteger sIdx = [[mid substringFromIndex:us.location + 1] integerValue];
                    if (aIdx >= 0 && (NSUInteger)aIdx < _audioTracks.count && sIdx >= 0 && (NSUInteger)sIdx < _segCount) {
                        body = [self buildAudioSegmentAtIndex:(NSUInteger)sIdx trackIndex:(NSUInteger)aIdx];
                        ctype = "audio/mp4";
                        if ((NSUInteger)sIdx + 1 < _segCount)
                            [self prefetchAudioSegmentAtIndex:(NSUInteger)sIdx + 1 trackIndex:(NSUInteger)aIdx];
                    }
                }
            } else if ([rel hasPrefix:LPS("sub_")] && [rel hasSuffix:LPS(".m3u8")]) {
                NSInteger tIdx = [[rel substringWithRange:NSMakeRange(4, rel.length - 9)] integerValue];
                __block NSData *sp = nil;
                LPRunSync(_muxThread, ^{
                    if (tIdx >= 0 && (NSUInteger)tIdx < self->_subPlaylists.count) sp = self->_subPlaylists[(NSUInteger)tIdx];
                });
                body = sp; ctype = "application/vnd.apple.mpegurl";
            } else if ([rel hasPrefix:LPS("sub_")] && [rel hasSuffix:LPS(".vtt")]) {
                NSString *mid = [rel substringWithRange:NSMakeRange(4, rel.length - 8)];
                NSRange us = [mid rangeOfString:LPS("_")];
                if (us.location != NSNotFound) {
                    NSInteger tIdx = [[mid substringToIndex:us.location] integerValue];
                    NSInteger sIdx = [[mid substringFromIndex:us.location + 1] integerValue];
                    if (tIdx >= 0 && (NSUInteger)tIdx < _subTracks.count && sIdx >= 0 && (NSUInteger)sIdx < _segCount) {
                        body = [self buildVttForTrack:(NSUInteger)tIdx segment:(NSUInteger)sIdx];
                        ctype = "text/vtt; charset=utf-8";
                    }
                }
            }
        }

        const char *connHdr = keepAlive ? "Connection: keep-alive\r\nKeep-Alive: timeout=30, max=512" : "Connection: close";
        const char *corsHdr = "Access-Control-Allow-Origin: *\r\n"
                              "Access-Control-Allow-Private-Network: true\r\n"
                              "Access-Control-Allow-Methods: GET, HEAD, OPTIONS\r\n"
                              "Access-Control-Allow-Headers: Range, Content-Type, Origin, Accept\r\n"
                              "Access-Control-Expose-Headers: Content-Length, Content-Range, Accept-Ranges, Content-Type";
        BOOL okSend = YES;
        if (streamDirectFile) {
            uint64_t total = _directFileSize;
            uint64_t rStart = 0, rEnd = total > 0 ? (total - 1) : 0;
            BOOL partial = NO;
            const char *rng = strcasestr(req, "\r\nRange: bytes=");
            if (rng && total > 0) {
                rng += 15;
                if (*rng == '-') {
                    unsigned long long suf = strtoull(rng + 1, NULL, 10);
                    if (suf > 0) {
                        rStart = (suf < total) ? (total - suf) : 0;
                        rEnd = total - 1;
                        partial = YES;
                    }
                } else {
                    char *dash = NULL;
                    unsigned long long s = strtoull(rng, &dash, 10);
                    if (dash && *dash == '-') {
                        unsigned long long e = (dash[1] >= '0' && dash[1] <= '9') ? strtoull(dash + 1, NULL, 10) : (total - 1);
                        if (s < total) {
                            rStart = s;
                            rEnd = MIN(total - 1, MAX(s, e));
                            partial = YES;
                        }
                    }
                }
            }
            uint64_t sendLen = total > 0 ? (rEnd - rStart + 1) : 0;
            LPCastLog([NSString stringWithFormat:@"HTTP %s %@ -> %d (%llu bytes, %s)",
                       isHead ? "HEAD" : "GET", relForLog, partial ? 206 : 200, sendLen, ctype]);
            char hdr[1024];
            int hlen = partial
                ? snprintf(hdr, sizeof(hdr),
                    "HTTP/1.1 206 Partial Content\r\nContent-Type: %s\r\nAccept-Ranges: bytes\r\n"
                    "Content-Range: bytes %llu-%llu/%llu\r\nContent-Length: %llu\r\n%s\r\n%s\r\n\r\n",
                    ctype, rStart, rEnd, total, sendLen, corsHdr, connHdr)
                : snprintf(hdr, sizeof(hdr),
                    "HTTP/1.1 200 OK\r\nContent-Type: %s\r\nAccept-Ranges: bytes\r\n"
                    "Content-Length: %llu\r\n%s\r\n%s\r\n\r\n",
                    ctype, sendLen, corsHdr, connHdr);
            okSend = SendAllBytes(cfd, hdr, (size_t)hlen);
            if (okSend && !isHead && sendLen > 0) {
                uint8_t *ioBuf = malloc(262144);
                uint64_t pos = rStart, rem = sendLen;
                while (rem > 0 && !atomic_load(&_stopped)) {
                    size_t chunk = (size_t)MIN((uint64_t)262144, rem);
                    ssize_t nr = pread(_directFd, ioBuf, chunk, (off_t)pos);
                    if (nr <= 0) { okSend = NO; break; }
                    if (!SendAllBytes(cfd, ioBuf, (size_t)nr)) { okSend = NO; break; }
                    pos += (uint64_t)nr;
                    rem -= (uint64_t)nr;
                }
                free(ioBuf);
            }
        } else if (!body) {
            if (_forChromecast || _directFileMode || _castPhotoMode) {
                LPCastLog([NSString stringWithFormat:@"HTTP %s %@ -> 404", isHead ? "HEAD" : "GET", relForLog]);
            }
            char r[768];
            int rlen = snprintf(r, sizeof(r), "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n%s\r\n%s\r\n\r\n", corsHdr, connHdr);
            okSend = SendAllBytes(cfd, r, (size_t)rlen);
        } else {
            size_t total = body.length;
            size_t rStart = 0, rEnd = total > 0 ? (total - 1) : 0;
            BOOL partial = NO;
            const char *rng = strcasestr(req, "\r\nRange: bytes=");
            if (rng && total > 0) {
                rng += 15;
                if (*rng == '-') {
                    unsigned long long suf = strtoull(rng + 1, NULL, 10);
                    if (suf > 0) {
                        rStart = (suf < total) ? (size_t)(total - suf) : 0;
                        rEnd = total - 1;
                        partial = YES;
                    }
                } else {
                    char *dash = NULL;
                    unsigned long long s = strtoull(rng, &dash, 10);
                    if (dash && *dash == '-') {
                        unsigned long long e = (dash[1] >= '0' && dash[1] <= '9') ? strtoull(dash + 1, NULL, 10) : (total - 1);
                        if (s < total) {
                            rStart = (size_t)s;
                            rEnd = (size_t)MIN((unsigned long long)(total - 1), MAX(s, e));
                            partial = YES;
                        }
                    }
                }
            }

            size_t sendLen = total > 0 ? (rEnd - rStart + 1) : 0;
            if (_forChromecast || _directFileMode || _castPhotoMode) {
                LPCastLog([NSString stringWithFormat:@"HTTP %s %@ -> %d (%zu bytes, %s)",
                           isHead ? "HEAD" : "GET", relForLog, partial ? 206 : 200, sendLen, ctype]);
            }
            char hdr[1024];
            int hlen;
            if (partial) {
                hlen = snprintf(hdr, sizeof(hdr),
                    "HTTP/1.1 206 Partial Content\r\nContent-Type: %s\r\nAccept-Ranges: bytes\r\n"
                    "Content-Range: bytes %zu-%zu/%zu\r\nContent-Length: %zu\r\n%s\r\n%s\r\n\r\n",
                    ctype, rStart, rEnd, total, sendLen, corsHdr, connHdr);
            } else {
                hlen = snprintf(hdr, sizeof(hdr),
                    "HTTP/1.1 200 OK\r\nContent-Type: %s\r\nAccept-Ranges: bytes\r\n"
                    "Content-Length: %zu\r\n%s\r\n%s\r\n\r\n",
                    ctype, sendLen, corsHdr, connHdr);
            }
            okSend = SendAllBytes(cfd, hdr, (size_t)hlen);
            if (okSend && !isHead && sendLen > 0)
                okSend = SendAllBytes(cfd, (const uint8_t *)body.bytes + rStart, sendLen);
        }

        if (!okSend || !keepAlive) break;
        if (buffered > reqLen) {
            memmove(req, req + reqLen, buffered - reqLen);
            buffered -= reqLen;
        } else {
            buffered = 0;
        }
    }
    close(cfd);
}

static NSString *EscapeM3U8Attr(NSString *s) {
    if (!s.length) return LPS("Subtitles");
    NSString *c = [s stringByReplacingOccurrencesOfString:LPS("\"") withString:LPS("'")];
    c = [c stringByReplacingOccurrencesOfString:LPS("\n") withString:LPS(" ")];
    return c;
}

- (BOOL)bindAndStartHttpListener {
    int sfd = socket(AF_INET, SOCK_STREAM, 0);
    if (sfd < 0) return NO;
    int yes = 1;
    setsockopt(sfd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = 0;
    if (bind(sfd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(sfd, 16) != 0) {
        close(sfd);
        return NO;
    }
    socklen_t alen = sizeof(addr);
    getsockname(sfd, (struct sockaddr *)&addr, &alen);
    _port = ntohs(addr.sin_port);
    _listenFd = sfd;
    _token = LPFmt("%08x", arc4random());
    _lanIP = FindLANIPv4();
    _isLocalhostOnly = [_lanIP isEqualToString:LPS("127.0.0.1")];
    _playlistURL = [NSURL URLWithString:LPFmt("http://%@:%u/%@/master.m3u8", _lanIP, _port, _token)];

    __weak LPHlsServer *weakSelf = self;
    dispatch_async(_acceptQueue, ^{
        for (;;) {
            LPHlsServer *s = weakSelf;
            if (!s || atomic_load(&s->_stopped) || s->_listenFd < 0) break;
            struct sockaddr_in cli; socklen_t clen = sizeof(cli);
            int cfd = accept(s->_listenFd, (struct sockaddr *)&cli, &clen);
            if (cfd < 0) {
                if (errno == EINTR) continue;
                break;
            }
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                @autoreleasepool { [s handleClient:cfd]; }
            });
        }
    });
    return YES;
}

- (BOOL)startDirectFileWithPath:(NSString *)path
                       mimeType:(NSString *)mimeType
                   externalSubs:(NSArray<LPSubCue *> *)extSubs
                externalSubName:(NSString *)extName
                externalSubLang:(NSString *)extLang
            externalSubsEnabled:(BOOL)extEnabled
                    subDelaySec:(double)subDelay
                    artworkJPEG:(NSData *)artworkJPEG {
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return NO;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size <= 0) { close(fd); return NO; }
    _directFileMode = YES;
    _directFd = fd;
    _directFileSize = (uint64_t)st.st_size;
    _directMimeType = mimeType.length ? mimeType : LPS("video/mp4");
    NSString *pe = path.pathExtension.lowercaseString;
    if ([_directMimeType isEqualToString:LPS("video/webm")]) _directExt = LPS("webm");
    else _directExt = pe.length ? pe : LPS("mp4");
    _subDelaySec = subDelay;
    _artworkJPEG = artworkJPEG;
    _title = path.lastPathComponent.stringByDeletingPathExtension;
    if (extSubs.count > 0) {
        LPHlsSubTrack *ext = [LPHlsSubTrack new];
        ext.isExternal = YES;
        ext.isDefault = extEnabled;
        ext.name = extName.length ? extName : LPS("External Subtitles");
        ext.lang = extLang.length ? extLang : LPS("en");
        ext.cues = extSubs;
        [_subTracks addObject:ext];
    }
    if (![self bindAndStartHttpListener]) { [self stop]; return NO; }
    return YES;
}

- (BOOL)startCastPhotoJPEG:(NSData *)jpeg title:(NSString *)title {
    if (!jpeg.length) return NO;
    _castPhotoMode = YES;
    _photoRev = 1;
    _castPhotoJPEG = jpeg;
    _title = title.length ? title : LPS("Photo");
    if (![self bindAndStartHttpListener]) { [self stop]; return NO; }
    return YES;
}

- (NSURL *)updateCastPhotoJPEG:(NSData *)jpeg title:(NSString *)title {
    if (!_castPhotoMode || !jpeg.length || atomic_load(&_stopped) || !_token.length) return nil;
    __block NSURL *out = nil;
    LPRunSync(_muxThread, ^{
        if (atomic_load(&self->_stopped)) return;
        self->_photoRev++;
        self->_castPhotoJPEG = jpeg;
        self->_title = title.length ? title : LPS("Photo");
        out = [NSURL URLWithString:LPFmt("http://%@:%u/%@/photo.jpg?p=%llu",
                                         self->_lanIP, self->_port, self->_token, self->_photoRev)];
    });
    return out;
}

- (BOOL)startWithPhotoCGImage:(CGImageRef)cg title:(NSString *)title {
    _photoMode = YES;
    _title = title.length ? title : LPS("Photo");
    NSData *initD = nil, *medD = nil;
    uint32_t w = 1920, h = 1080;
    if (!EncodePhotoToH264StillFMP4(cg, _title, &initD, &medD, &w, &h)) {
        _rejectReason = LPS("Couldn’t prepare photo for AirPlay");
        [self stop];
        return NO;
    }
    _photoRev = 1;
    _photoInitData = initD;
    _photoSegData = medD;
    _indexM3U8 = [LPFmt("#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:60\n#EXT-X-MEDIA-SEQUENCE:0\n"
                        "#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-INDEPENDENT-SEGMENTS\n"
                        "#EXT-X-MAP:URI=\"init.mp4?p=1\"\n#EXTINF:60.000,\nphoto.m4s?p=1\n#EXT-X-ENDLIST\n")
                  dataUsingEncoding:NSUTF8StringEncoding];
    _masterM3U8 = [LPFmt("#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n"
                         "#EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=%ux%u,CODECS=\"avc1.640028\",VIDEO-RANGE=SDR\n"
                         "index.m3u8?p=1\n", w, h)
                   dataUsingEncoding:NSUTF8StringEncoding];
    if (![self bindAndStartHttpListener]) { [self stop]; return NO; }
    _playlistURL = [NSURL URLWithString:LPFmt("http://%@:%u/%@/master.m3u8?p=1", _lanIP, _port, _token)];
    return YES;
}

- (NSURL *)updatePhotoCGImage:(CGImageRef)cg title:(NSString *)title {
    if (!_photoMode || atomic_load(&_stopped) || !_token.length) return nil;
    NSData *initD = nil, *medD = nil;
    uint32_t w = 1920, h = 1080;
    if (!EncodePhotoToH264StillFMP4(cg, title.length ? title : LPS("Photo"), &initD, &medD, &w, &h)) return nil;
    __block NSURL *outURL = nil;
    LPRunSync(_muxThread, ^{
        if (atomic_load(&self->_stopped)) return;
        self->_photoRev++;
        self->_photoInitData = initD;
        self->_photoSegData = medD;
        uint64_t rev = self->_photoRev;
        self->_indexM3U8 = [LPFmt("#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:60\n#EXT-X-MEDIA-SEQUENCE:0\n"
                                  "#EXT-X-PLAYLIST-TYPE:VOD\n#EXT-X-INDEPENDENT-SEGMENTS\n"
                                  "#EXT-X-MAP:URI=\"init.mp4?p=%llu\"\n#EXTINF:60.000,\nphoto.m4s?p=%llu\n#EXT-X-ENDLIST\n",
                                  rev, rev) dataUsingEncoding:NSUTF8StringEncoding];
        self->_masterM3U8 = [LPFmt("#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n"
                                   "#EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=%ux%u,CODECS=\"avc1.640028\",VIDEO-RANGE=SDR\n"
                                   "index.m3u8?p=%llu\n", w, h, rev) dataUsingEncoding:NSUTF8StringEncoding];
        outURL = [NSURL URLWithString:LPFmt("http://%@:%u/%@/master.m3u8?p=%llu", self->_lanIP, self->_port, self->_token, rev)];
    });
    return outURL;
}

static NSString *FormatIsoDateOffset(double sec) {
    int64_t ms = MAX((int64_t)0, (int64_t)llround(sec * 1000.0));
    long long s = ms / 1000LL, r = ms % 1000LL;
    long long h = (s / 3600LL) % 24LL, m = (s / 60LL) % 60LL, ss = s % 60LL;
    long long day = 1 + (s / 86400LL);
    return LPFmt("2000-01-%02lldT%02lld:%02lld:%02lld.%03lldZ", day, h, m, ss, r);
}

- (BOOL)startWithPath:(NSString *)path
  preferredAudioTrack:(uint64_t)prefAudio
       activeSubTrack:(uint64_t)activeSub
         externalSubs:(NSArray<LPSubCue *> *)extSubs
      externalSubName:(NSString *)extName
      externalSubLang:(NSString *)extLang
  externalSubsEnabled:(BOOL)extEnabled
          subDelaySec:(double)subDelay
           initialSec:(double)initialSec
             chapters:(NSArray<LPChapter *> *)chapters
          artworkJPEG:(NSData *)artworkJPEG
        forChromecast:(BOOL)forChromecast {
    _forChromecast = forChromecast;
    _subDelaySec = subDelay;
    _title = path.lastPathComponent.stringByDeletingPathExtension;
    _artworkJPEG = artworkJPEG;
    _chapters = chapters;
    _videoRangeStr = LPS("SDR");
    _frameRate = 0.0;
    BOOL isHEVC = NO;
    BOOL isAVC = NO;
    _rw = 1920; _rh = 1080;
    _vCodecStr = LPS("avc1.640028");
    _aCodecStr = nil;
    uint64_t fileSizeBytes = 0;

    if (extSubs.count > 0) {
        LPHlsSubTrack *ext = [LPHlsSubTrack new];
        ext.isExternal = YES;
        ext.isDefault = extEnabled;
        ext.name = extName.length ? extName : LPS("External Subtitles");
        ext.lang = extLang.length ? extLang : LPS("en");
        ext.cues = extSubs;
        [_subTracks addObject:ext];
    }

    BOOL openedDemux = NO;
    BOOL hadExactCues = NO;
    if (MMapFile(path, &_fd, &_bytes, &_fileLen)) {
        fileSizeBytes = _fileLen;
        LPRunSync(_muxThread, ^{
            self->_demux = redroom_media_open(self->_bytes, self->_fileLen);
        });
        openedDemux = (_demux != 0);
    }

    NSMutableArray<NSNumber *> *starts = [NSMutableArray array];
    NSUInteger defAudioIdx = 0;
    if (openedDemux) {
        __block NSArray<LPChapter *> *parsedChaps = nil;
        __block NSArray<LPMediaTrackInfo *> *tracks = nil;
        LPRunSync(_muxThread, ^{
            tracks = ReadMediaInfo(self->_demux, self->_bytes, self->_fileLen, &self->_durNs, &parsedChaps);
        });
        if (!_chapters.count && parsedChaps.count) _chapters = parsedChaps;
        NSMutableArray<LPMediaTrackInfo *> *rawAuds = [NSMutableArray array];
        for (LPMediaTrackInfo *t in tracks) {
            if (t.kind == 1 && (!_vTrack || t.isDefault)) _vTrack = t;
            else if (t.kind == 2) {
                [rawAuds addObject:t];
                if (prefAudio && t.number == prefAudio) _aTrack = t;
                else if (!_aTrack || (!prefAudio && t.isDefault)) _aTrack = t;
            } else if (t.kind == 17 && IsTextSubtitleCodec(t.codecID)) {
                LPHlsSubTrack *st = [LPHlsSubTrack new];
                st.isExternal = NO;
                st.trackNum = t.number;
                st.isAss = [t.codecID containsString:LPS("ASS")] || [t.codecID containsString:LPS("SSA")];
                st.isDefault = (!extEnabled && activeSub != 0 && t.number == activeSub);
                st.lang = (t.language.length && ![t.language isEqualToString:LPS("und")]) ? t.language : LPS("und");
                st.name = t.name.length ? t.name : (t.language.length ? t.language.uppercaseString : LPFmt("Subtitle %llu", t.number));
                [_subTracks addObject:st];
            }
        }
        isAVC  = [_vTrack.codecID isEqualToString:LPS("V_MPEG4/ISO/AVC")];
        isHEVC = [_vTrack.codecID isEqualToString:LPS("V_MPEGH/ISO/HEVC")];
        if (!_vTrack || (!isAVC && !isHEVC)) {
            _rejectReason = forChromecast
                ? LPS("Chromecast HLS requires H.264 or HEVC video")
                : LPS("AirPlay requires H.264 or HEVC — use Screen Mirroring for this codec");
            [self stop];
            return NO;
        }
        _vFmt = CreateVideoFormat(_vTrack, NULL, 0);
        if (!_vFmt) { [self stop]; return NO; }

        // HDR & frame rate signaling for Apple TV 4K Match Dynamic Range / Match Frame Rate
        // Check both Matroska Colour element AND HEVC/AVC bitstream VUI parsed into _vFmt!
        if (_vTrack.colorTransfer == 16) _videoRangeStr = LPS("PQ");
        else if (_vTrack.colorTransfer == 18) _videoRangeStr = LPS("HLG");
        else {
            CFTypeRef tf = CMFormatDescriptionGetExtension(_vFmt, kCMFormatDescriptionExtension_TransferFunction);
            if (tf && CFEqual(tf, kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ)) _videoRangeStr = LPS("PQ");
            else if (tf && CFEqual(tf, kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG)) _videoRangeStr = LPS("HLG");
        }
        if (_vTrack.defaultDurationNs > 0) {
            double fps = 1e9 / (double)_vTrack.defaultDurationNs;
            if (fps >= 10.0 && fps <= 120.5) _frameRate = fps;
        }

        // Build HLS audio renditions.
        // - For Apple AirPlay: multi-track demuxed audio when >1 audio track, AC-3 passthrough when uniform.
        // - For Chromecast / Google TV (Chrome MSE / Shaka): ALWAYS single muxed video+audio track and ALWAYS
        //   transcode non-AAC audio (including AC-3, E-AC-3, FLAC, Opus, Vorbis, PCM, ALAC, MP3) to universal
        //   48 kHz stereo AAC-LC (mp4a.40.2) so MSE never rejects AC-3 on non-passthrough TVs!
        BOOL forceUniformAAC = forChromecast;
        if (!forceUniformAAC && rawAuds.count > 1) {
            NSString *firstCid = nil;
            for (LPMediaTrackInfo *a in rawAuds) {
                BOOL pass = IsMP4PassthroughAudio(a.codecID) && ![a.codecID isEqualToString:LPS("A_EAC3")];
                NSString *tag = pass ? ([a.codecID isEqualToString:LPS("A_AC3")] ? LPS("ac-3") : LPS("mp4a.40.2")) : LPS("mp4a.40.2");
                if (!firstCid) firstCid = tag;
                else if (![firstCid isEqualToString:tag]) { forceUniformAAC = YES; break; }
            }
        }
        for (LPMediaTrackInfo *a in rawAuds) {
            CMAudioFormatDescriptionRef af = NULL, sf = NULL;
            BOOL xcod = NO;
            NSString *ac = LPS("mp4a.40.2");
            BOOL isAAC = [a.codecID isEqualToString:LPS("A_AAC")] || [a.codecID hasPrefix:LPS("A_AAC/")];
            BOOL canPass = forChromecast
                ? isAAC
                : (IsMP4PassthroughAudio(a.codecID) && ![a.codecID isEqualToString:LPS("A_EAC3")] &&
                   (!forceUniformAAC || ![a.codecID isEqualToString:LPS("A_AC3")]));
            if (canPass) {
                af = CreateAudioFormat(a);
                if ([a.codecID isEqualToString:LPS("A_AC3")]) ac = LPS("ac-3");
                else if (isAAC && a.codecPrivate.length >= 2) {
                    uint8_t objType = (((const uint8_t *)a.codecPrivate.bytes)[0] >> 3) & 0x1F;
                    if (objType == 5 || objType == 29) ac = LPS("mp4a.40.5");
                }
            } else {
                sf = CreateAudioFormat(a);
                if (sf) { af = CreateAAC48kStereoFormat(); xcod = (af != NULL); }
            }
            if (af) {
                LPHlsAudioTrack *at = [LPHlsAudioTrack new];
                at.track = a;
                [at setFmt:af];
                if (sf) [at setSrcFmt:sf];
                at.transcode = xcod;
                at.channels = xcod ? 2 : (a.channels ?: 2);
                at.lang = (a.language.length && ![a.language isEqualToString:LPS("und")]) ? a.language : LPS("und");
                at.name = a.displayLabel;
                at.codecStr = ac;
                at.isDefault = (_aTrack && a.number == _aTrack.number);
                if (at.isDefault) defAudioIdx = _audioTracks.count;
                [_audioTracks addObject:at];
                CFRelease(af);
            }
            if (sf) CFRelease(sf);
        }

        if (!forChromecast && _audioTracks.count > 1) {
            _demuxedAudio = YES;
            _aCodecStr = _audioTracks[defAudioIdx].codecStr;
        } else if (_audioTracks.count >= 1) {
            // Pick preferred/default decodable track (automatically skips undecodable DTS/TrueHD if another exists).
            LPHlsAudioTrack *picked = _audioTracks[defAudioIdx < _audioTracks.count ? defAudioIdx : 0];
            _aTrack = picked.track;
            _aFmt = (CMAudioFormatDescriptionRef)CFRetain([picked fmt]);
            if ([picked srcFmt]) _srcAudioFmt = (CMAudioFormatDescriptionRef)CFRetain([picked srcFmt]);
            _transcodeAudio = picked.transcode;
            _aCodecStr = picked.codecStr;
        }

        __block uint64_t cueBytes = 0;
        __block int64_t *rawCues = NULL;
        LPRunSync(_muxThread, ^{
            cueBytes = redroom_media_cues(self->_demux, NULL, 0);
            if (cueBytes >= 16) {
                rawCues = malloc((size_t)cueBytes);
                redroom_media_cues(self->_demux, (uint8_t *)rawCues, cueBytes);
            }
        });
        if (cueBytes >= 16 && rawCues) {
            hadExactCues = YES;
            size_t nCues = (size_t)(cueBytes / 8);
            qsort(rawCues, nCues, sizeof(int64_t), CompareI64);
            int64_t lastStart = -1;
            for (size_t i = 0; i < nCues; i++) {
                int64_t t = MAX((int64_t)0, rawCues[i]);
                if (lastStart < 0) {
                    [starts addObject:@(0LL)];
                    lastStart = 0;
                } else if (t >= lastStart + 5000000000LL && (_durNs <= 0 || _durNs - t >= 1500000000LL)) {
                    [starts addObject:@(t)];
                    lastStart = t;
                }
            }
            free(rawCues);
        }
        if (!starts.count) {
            int64_t totalNs = _durNs > 0 ? _durNs : 6000000000LL;
            for (int64_t t = 0; t < totalNs; t += 6000000000LL) {
                if (t > 0 && totalNs - t < 1500000000LL) break;
                [starts addObject:@(t)];
            }
        }
        _rw = _vTrack.displayWidth ?: (_vTrack.width ?: 1920);
        _rh = _vTrack.displayHeight ?: (_vTrack.height ?: 1080);
        _vCodecStr = isHEVC ? LPS("hvc1.1.6.L120.90") : LPS("avc1.640028");
        if (isAVC && _vTrack.codecPrivate.length >= 4) {
            const uint8_t *cp = _vTrack.codecPrivate.bytes;
            _vCodecStr = LPFmt("avc1.%02x%02x%02x", cp[1], cp[2], cp[3]);
        } else if (isHEVC && _vTrack.codecPrivate.length >= 13) {
            _vCodecStr = FormatHEVCCodecString(_vTrack.codecPrivate.bytes, _vTrack.codecPrivate.length);
        }
    } else {
        // Fallback: AVURLAsset passthrough mode (MP4/M4V/MOV with external WebVTT subs or Chromecast audio transcode)
        if (_bytes) { munmap((void *)_bytes, _fileLen); _bytes = NULL; _fileLen = 0; }
        if (_fd >= 0) { close(_fd); _fd = -1; }
        struct stat st;
        if (stat(path.fileSystemRepresentation, &st) == 0) fileSizeBytes = (uint64_t)st.st_size;
        _avAsset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
        _avVTrack = [_avAsset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        _avATrack = [_avAsset tracksWithMediaType:AVMediaTypeAudio].firstObject;
        if (!_avVTrack) {
            _rejectReason = forChromecast ? LPS("No video track found to cast") : LPS("No video track found for AirPlay");
            [self stop];
            return NO;
        }
        double dSec = CMTimeGetSeconds(_avAsset.duration);
        _durNs = (isfinite(dSec) && dSec > 0) ? (int64_t)llround(dSec * 1e9) : 6000000000LL;
        CMFormatDescriptionRef vf = (__bridge CMFormatDescriptionRef)_avVTrack.formatDescriptions.firstObject;
        if (!vf) { [self stop]; return NO; }
        FourCharCode sub = CMFormatDescriptionGetMediaSubType(vf);
        isAVC = (sub == kCMVideoCodecType_H264);
        isHEVC = (sub == kCMVideoCodecType_HEVC || sub == 'hev1');
        if (!isAVC && !isHEVC) {
            _rejectReason = forChromecast
                ? LPS("Chromecast HLS requires H.264 or HEVC video")
                : LPS("AirPlay subtitles require H.264 or HEVC");
            [self stop];
            return NO;
        }
        _vFmt = (CMVideoFormatDescriptionRef)CFRetain(vf);
        CFTypeRef tf = CMFormatDescriptionGetExtension(vf, kCMFormatDescriptionExtension_TransferFunction);
        if (tf && CFEqual(tf, kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ)) _videoRangeStr = LPS("PQ");
        else if (tf && CFEqual(tf, kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG)) _videoRangeStr = LPS("HLG");
        if (_avVTrack.nominalFrameRate >= 10.0f && _avVTrack.nominalFrameRate <= 120.5f)
            _frameRate = (double)_avVTrack.nominalFrameRate;
        if (_avATrack) {
            CMFormatDescriptionRef af = (__bridge CMFormatDescriptionRef)_avATrack.formatDescriptions.firstObject;
            if (af) {
                FourCharCode asub = CMFormatDescriptionGetMediaSubType(af);
                if (forChromecast && asub != kAudioFormatMPEG4AAC) {
                    _aFmt = CreateAAC48kStereoFormat();
                    _transcodeAudio = (_aFmt != NULL);
                    _aCodecStr = LPS("mp4a.40.2");
                } else {
                    _aFmt = (CMAudioFormatDescriptionRef)CFRetain(af);
                }
            }
        }
        _avAssetMode = YES;
        CGSize nat = CGSizeApplyAffineTransform(_avVTrack.naturalSize, _avVTrack.preferredTransform);
        _rw = (uint32_t)MAX(1.0, fabs(nat.width));
        _rh = (uint32_t)MAX(1.0, fabs(nat.height));
        _vCodecStr = ExtractCodecStringFromFormatDesc(_vFmt, isAVC, isHEVC);
        int64_t stepNs = 8000000000LL;
        for (int64_t t = 0; t < _durNs; t += stepNs) {
            if (t > 0 && _durNs - t < 2000000000LL) break;
            [starts addObject:@(t)];
        }
    }

    if (!starts.count) [starts addObject:@(0LL)];
    _segCount = starts.count;
    _segStartsNs = malloc(_segCount * sizeof(int64_t));
    _segDursSec  = malloc(_segCount * sizeof(double));
    double maxDur = 6.0;
    for (NSUInteger i = 0; i < _segCount; i++) _segStartsNs[i] = starts[i].longLongValue;
    for (NSUInteger i = 0; i < _segCount; i++) {
        int64_t nextNs = (i + 1 < _segCount) ? _segStartsNs[i + 1] : MAX(_durNs, _segStartsNs[i] + 1000000000LL);
        double d = MAX(0.5, (double)(nextNs - _segStartsNs[i]) / 1e9);
        _segDursSec[i] = d;
        if (d > maxDur) maxDur = d;
    }

    // Pre-warm segment 0 (init.mp4), default audio track 0 (if demuxed), iframe 0 (Apple TV trick play), and mid-movie curIdx!
    if (![self buildSegmentAtIndex:0] || !_initData.length) {
        _rejectReason = forChromecast
            ? LPS("Couldn’t prepare HLS stream for Chromecast")
            : LPS("Couldn’t prepare HLS AirPlay stream — use Screen Mirroring");
        [self stop];
        return NO;
    }
    if (_demuxedAudio && _audioTracks.count > 1) {
        [self buildAudioSegmentAtIndex:0 trackIndex:defAudioIdx];
    }
    BOOL okIframe = !forChromecast && ([self buildIFrameAtIndex:0] != nil && _iframeInitData.length > 0);
    if (initialSec > 1.0 && _segCount > 1) {
        int64_t initNs = (int64_t)(initialSec * 1e9);
        NSUInteger curIdx = 0;
        for (NSUInteger i = 1; i < _segCount; i++) {
            if (_segStartsNs[i] <= initNs) curIdx = i; else break;
        }
        if (curIdx > 0) {
            [self buildSegmentAtIndex:curIdx];
            if (_demuxedAudio && _audioTracks.count > 1) [self buildAudioSegmentAtIndex:curIdx trackIndex:defAudioIdx];
        }
    }

    _targetDur = (int)ceil(maxDur) + 2;
    if (_avAssetMode && _targetDur < 14) _targetDur = 14;
    if (openedDemux && !hadExactCues && _targetDur < 16) _targetDur = 16;
    if (openedDemux && _segCount > 1 && _targetDur < 10) _targetDur = 10;

    NSMutableString *idxPl = [NSMutableString stringWithCapacity:_segCount * 36 + 384];
    NSMutableString *castIdxPl = [NSMutableString stringWithCapacity:_segCount * 36 + 256];
    NSString *idxHdr = LPFmt("#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:%d\n"
                             "#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n"
                             "#EXT-X-INDEPENDENT-SEGMENTS\n#EXT-X-MAP:URI=\"init.mp4\"\n", _targetDur);
    [idxPl appendString:idxHdr];
    [castIdxPl appendString:idxHdr];
    if (_chapters.count > 0) {
        [idxPl appendString:LPS("#EXT-X-PROGRAM-DATE-TIME:2000-01-01T00:00:00.000Z\n")];
        double totalSec = MAX(1.0, (double)_durNs / 1e9);
        for (NSUInteger c = 0; c < _chapters.count; c++) {
            LPChapter *ch = _chapters[c];
            double nextS = (c + 1 < _chapters.count) ? _chapters[c + 1].startSec : totalSec;
            double cdur = MAX(0.5, nextS - ch.startSec);
            [idxPl appendFormat:LPS("#EXT-X-DATERANGE:ID=\"ch%lu\",START-DATE=\"%@\",DURATION=%.3f,X-TITLE=\"%@\"\n"),
             (unsigned long)c, FormatIsoDateOffset(ch.startSec), cdur, EscapeM3U8Attr(ch.title)];
        }
    }
    for (NSUInteger i = 0; i < _segCount; i++) {
        NSString *segLine = LPFmt("#EXTINF:%.3f,\nseg_%lu.m4s\n", _segDursSec[i], (unsigned long)i);
        [idxPl appendString:segLine];
        [castIdxPl appendString:segLine];
    }
    [idxPl appendString:LPS("#EXT-X-ENDLIST\n")];
    [castIdxPl appendString:LPS("#EXT-X-ENDLIST\n")];
    _indexM3U8 = [idxPl dataUsingEncoding:NSUTF8StringEncoding];
    _castIndexM3U8 = [castIdxPl dataUsingEncoding:NSUTF8StringEncoding];

    if (_demuxedAudio && _audioTracks.count > 1) {
        for (NSUInteger a = 0; a < _audioTracks.count; a++) {
            NSMutableString *ap = [NSMutableString stringWithCapacity:_segCount * 36 + 220];
            [ap appendFormat:LPS("#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:%d\n"
                                 "#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n"
                                 "#EXT-X-INDEPENDENT-SEGMENTS\n#EXT-X-MAP:URI=\"aud_%lu_init.mp4\"\n"),
             _targetDur, (unsigned long)a];
            for (NSUInteger i = 0; i < _segCount; i++) {
                [ap appendFormat:LPS("#EXTINF:%.3f,\naud_%lu_%lu.m4s\n"), _segDursSec[i], (unsigned long)a, (unsigned long)i];
            }
            [ap appendString:LPS("#EXT-X-ENDLIST\n")];
            [_audioPlaylists addObject:[ap dataUsingEncoding:NSUTF8StringEncoding]];
        }
    }

    if (okIframe) {
        NSMutableString *ip = [NSMutableString stringWithCapacity:_segCount * 36 + 220];
        [ip appendFormat:LPS("#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:%d\n"
                             "#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n"
                             "#EXT-X-I-FRAMES-ONLY\n#EXT-X-MAP:URI=\"iframe_init.mp4\"\n"), _targetDur];
        for (NSUInteger i = 0; i < _segCount; i++) {
            [ip appendFormat:LPS("#EXTINF:%.3f,\niframe_%lu.m4s\n"), _segDursSec[i], (unsigned long)i];
        }
        [ip appendString:LPS("#EXT-X-ENDLIST\n")];
        _iframesM3U8 = [ip dataUsingEncoding:NSUTF8StringEncoding];
    }

    if (!_demuxedAudio) {
        if (_aFmt && _initHasAudio) {
            if (_avAssetMode && !_transcodeAudio) {
                FourCharCode asub = CMFormatDescriptionGetMediaSubType(_aFmt);
                if (asub == kAudioFormatAC3) _aCodecStr = LPS("ac-3");
                else if (asub == kAudioFormatEnhancedAC3) _aCodecStr = LPS("ec-3");
                else _aCodecStr = LPS("mp4a.40.2");
            } else if (_avAssetMode && _transcodeAudio) {
                _aCodecStr = LPS("mp4a.40.2");
            }
        } else {
            _aCodecStr = nil;
        }
    }
    double durSec = MAX(1.0, (double)_durNs / 1e9);
    _bw = (uint64_t)MAX(1000000.0, MIN(80000000.0, ((double)fileSizeBytes * 8.0) / durSec));
    [self rebuildMasterAndSubPlaylistsLocked];

    if (![self bindAndStartHttpListener]) { [self stop]; return NO; }
    return YES;
}

- (void)stop {
    if (atomic_exchange(&_stopped, YES)) return;
    if (_listenFd >= 0) { shutdown(_listenFd, SHUT_RDWR); close(_listenFd); _listenFd = -1; }
    LPRunSync(_muxThread, ^{
        [self->_segCache removeAllObjects];
        [self->_segOrder removeAllObjects];
        [self->_audCache removeAllObjects];
        [self->_audOrder removeAllObjects];
        [self->_iframeCache removeAllObjects];
        [self->_iframeOrder removeAllObjects];
        [self->_vttCache removeAllObjects];
        [self->_vttOrder removeAllObjects];
        [self->_audioTracks removeAllObjects];
        [self->_audioPlaylists removeAllObjects];
        self->_avAsset = nil; self->_avVTrack = nil; self->_avATrack = nil;
        if (self->_demux) { redroom_media_drop(self->_demux); self->_demux = 0; }
        if (self->_vFmt) { CFRelease(self->_vFmt); self->_vFmt = NULL; }
        if (self->_aFmt) { CFRelease(self->_aFmt); self->_aFmt = NULL; }
        if (self->_srcAudioFmt) { CFRelease(self->_srcAudioFmt); self->_srcAudioFmt = NULL; }
        if (self->_bytes) { munmap((void *)self->_bytes, self->_fileLen); self->_bytes = NULL; self->_fileLen = 0; }
        if (self->_fd >= 0) { close(self->_fd); self->_fd = -1; }
        if (self->_directFd >= 0) { close(self->_directFd); self->_directFd = -1; }
        self->_castPhotoJPEG = nil;
    });
    [_muxThread stop];
}
@end

#pragma mark - Opt-In Online Subtitle Search & Auto-Fetch (OpenSubtitles)

static const char kSubLangTable[] =
    "eng|en|English\nspa|es|Spanish\nfre|fr|French\nger|de|German\nita|it|Italian\n"
    "por|pt|Portuguese\npob|pt-BR|Portuguese (BR)\njpn|ja|Japanese\nkor|ko|Korean\n"
    "chi|zh|Chinese\nzht|zh-Hant|Chinese (Trad)\nrus|ru|Russian\nara|ar|Arabic\n"
    "dut|nl|Dutch\npol|pl|Polish\ntur|tr|Turkish\nswe|sv|Swedish\nnor|no|Norwegian\n"
    "dan|da|Danish\nfin|fi|Finnish\nhin|hi|Hindi\nheb|he|Hebrew\nvie|vi|Vietnamese\n"
    "tha|th|Thai\nukr|uk|Ukrainian\ncze|cs|Czech\nrum|ro|Romanian\nhun|hu|Hungarian\n"
    "gre|el|Greek\nind|id|Indonesian\n";

static BOOL LookupSubLangRow(NSUInteger idx, NSString **outIso3, NSString **outBcp47, NSString **outName) {
    const char *p = kSubLangTable;
    for (NSUInteger cur = 0; *p; cur++) {
        const char *nl = strchr(p, '\n');
        const char *end = nl ? nl : (p + strlen(p));
        if (cur == idx) {
            const char *b1 = memchr(p, '|', (size_t)(end - p));
            const char *b2 = b1 ? memchr(b1 + 1, '|', (size_t)(end - (b1 + 1))) : NULL;
            if (!b1 || !b2) return NO;
            if (outIso3)  *outIso3  = [[NSString alloc] initWithBytes:p length:(size_t)(b1 - p) encoding:NSUTF8StringEncoding];
            if (outBcp47) *outBcp47 = [[NSString alloc] initWithBytes:b1 + 1 length:(size_t)(b2 - (b1 + 1)) encoding:NSUTF8StringEncoding];
            if (outName)  *outName  = [[NSString alloc] initWithBytes:b2 + 1 length:(size_t)(end - (b2 + 1)) encoding:NSUTF8StringEncoding];
            return YES;
        }
        if (!nl) break;
        p = nl + 1;
    }
    return NO;
}

static BOOL FindSubLangByCode(NSString *code, NSString **outIso3, NSString **outBcp47, NSString **outName) {
    if (!code.length) return NO;
    NSString *lc = code.lowercaseString;
    if ([lc hasPrefix:LPS("pt-br")] || [lc hasPrefix:LPS("pt_br")])
        return LookupSubLangRow(6, outIso3, outBcp47, outName);
    NSRange dash = [lc rangeOfString:LPS("-")];
    NSString *base = dash.location != NSNotFound ? [lc substringToIndex:dash.location] : lc;
    NSString *iso3 = nil, *bcp = nil, *nm = nil;
    for (NSUInteger i = 0; LookupSubLangRow(i, &iso3, &bcp, &nm); i++) {
        if ([base isEqualToString:iso3] || [base isEqualToString:bcp]) {
            if (outIso3) *outIso3 = iso3;
            if (outBcp47) *outBcp47 = bcp;
            if (outName) *outName = nm;
            return YES;
        }
    }
    return NO;
}

static NSString *LPDefaultSubtitleLang3(void) {
    NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:LPS("onlineSubtitlesLang")];
    if (saved.length) return saved;
    NSString *iso3 = nil;
    if (FindSubLangByCode(NSLocale.preferredLanguages.firstObject, &iso3, NULL, NULL) && iso3.length) return iso3;
    return LPS("eng");
}

static NSString *LPSubtitleCacheDir(void) {
    NSString *base = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
    if (!base.length) return nil;
    NSString *dir = [base stringByAppendingPathComponent:LPS("Redroom/Subtitles")];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static NSString *LPComputeOpenSubtitlesHash(NSString *path, uint64_t *outSize) {
    if (!path.length || LPIsPhotoURI(path) || LPIsStreamURL(path)) return nil;
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) return nil;
    struct stat st;
    if (fstat(fd, &st) != 0 || st.st_size < 65536) { close(fd); return nil; }
    uint64_t fsz = (uint64_t)st.st_size;
    if (outSize) *outSize = fsz;
    uint64_t hash = fsz;
    uint64_t buf[8192];
    if (pread(fd, buf, sizeof(buf), 0) == (ssize_t)sizeof(buf)) {
        for (size_t i = 0; i < 8192; i++) hash += buf[i];
    }
    if (pread(fd, buf, sizeof(buf), (off_t)(fsz - sizeof(buf))) == (ssize_t)sizeof(buf)) {
        for (size_t i = 0; i < 8192; i++) hash += buf[i];
    }
    close(fd);
    return LPFmt("%016llx", hash);
}

LP_DIRECT_MEMBERS
@interface LPOnlineSubResult : NSObject
@property (nonatomic) NSString *subId;
@property (nonatomic) NSString *downloadURL;
@property (nonatomic) NSString *lang3;
@property (nonatomic) NSString *langName;
@property (nonatomic) NSString *bcp47;
@property (nonatomic) NSString *fileName;
@property (nonatomic) NSString *releaseName;
@property (nonatomic) NSString *releaseGroup;
@property (nonatomic) NSString *releaseFormat;
@property (nonatomic) NSInteger fpsMilli;
@property (nonatomic) BOOL isHashMatch;
@property (nonatomic) BOOL isReleaseMatch;
@property (nonatomic) NSInteger score;
@end
@implementation LPOnlineSubResult
@end

static BOOL IsMediaNoiseToken(NSString *t) {
    static const char kNoise[] =
        "|2160p|1080p|720p|480p|4k|uhd|hdr|hdr10|dv|dovi|dolby|"
        "bluray|bdrip|brrip|webrip|webdl|web|hdtv|dvdrip|remux|hdrip|"
        "x264|x265|h264|h265|hevc|avc|av1|xvid|divx|10bit|8bit|"
        "aac|ac3|eac3|ddp|dd5|dts|dtshd|truehd|atmos|flac|mp3|"
        "5.1|7.1|2.0|proper|repack|extended|unrated|directors|cut|"
        "imax|internal|multi|dual|dubbed|subbed|nf|amzn|dsnp|atvp|hmax|";
    const char *s = t.lowercaseString.UTF8String;
    if (!s || !*s || strlen(s) > 20) return NO;
    char needle[24];
    snprintf(needle, sizeof(needle), "|%s|", s);
    return strstr(kNoise, needle) != NULL;
}

typedef struct {
    int year;
    int season;
    int episode;
} LPParsedMediaNums;

static NSString *LPParseMediaQuery(NSString *rawName, LPParsedMediaNums *nums, NSMutableSet<NSString *> *releaseTokens) {
    if (nums) *nums = (LPParsedMediaNums){0, 0, 0};
    NSString *s = rawName.stringByDeletingPathExtension;
    if (!s.length) return LPS("");
    // Strip bracketed tags like [YTS.MX] or [1080p]
    NSRegularExpression *brRx = [NSRegularExpression regularExpressionWithPattern:LPS("\\[[^\\]]*\\]") options:0 error:nil];
    s = [brRx stringByReplacingMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:LPS(" ")];
    s = [s stringByReplacingOccurrencesOfString:LPS(".") withString:LPS(" ")];
    s = [s stringByReplacingOccurrencesOfString:LPS("_") withString:LPS(" ")];
    s = [s stringByReplacingOccurrencesOfString:LPS("(") withString:LPS(" ")];
    s = [s stringByReplacingOccurrencesOfString:LPS(")") withString:LPS(" ")];

    // Match S01E02 or 1x02
    NSRegularExpression *epRx = [NSRegularExpression regularExpressionWithPattern:LPS("\\b(?:S(\\d{1,2})\\s*E(\\d{1,3})|(\\d{1,2})x(\\d{2,3}))\\b")
                                                                          options:NSRegularExpressionCaseInsensitive error:nil];
    NSTextCheckingResult *epm = [epRx firstMatchInString:s options:0 range:NSMakeRange(0, s.length)];
    NSUInteger cutAt = s.length;
    if (epm) {
        NSRange sr = [epm rangeAtIndex:1].location != NSNotFound ? [epm rangeAtIndex:1] : [epm rangeAtIndex:3];
        NSRange er = [epm rangeAtIndex:2].location != NSNotFound ? [epm rangeAtIndex:2] : [epm rangeAtIndex:4];
        if (nums) {
            nums->season = [[s substringWithRange:sr] intValue];
            nums->episode = [[s substringWithRange:er] intValue];
        }
        cutAt = MIN(cutAt, epm.range.location);
    }

    NSArray<NSString *> *parts = [s componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    NSMutableArray<NSString *> *titleParts = [NSMutableArray array];
    NSUInteger pos = 0;
    BOOL hitStop = NO;
    for (NSString *raw in parts) {
        if (!raw.length) continue;
        NSString *tok = raw;
        if (releaseTokens && tok.length >= 2) {
            NSArray<NSString *> *sub = [tok.lowercaseString componentsSeparatedByString:LPS("-")];
            for (NSString *st in sub) if (st.length >= 2) [releaseTokens addObject:st];
        }
        NSRange found = [s rangeOfString:tok options:0 range:NSMakeRange(pos, s.length - pos)];
        if (found.location != NSNotFound) pos = found.location + found.length;
        if (found.location != NSNotFound && found.location >= cutAt) { hitStop = YES; continue; }
        if (hitStop) continue;

        // Check 4-digit movie year (only after at least 1 title word, so "2001 A Space Odyssey" keeps "2001")
        if (titleParts.count > 0 && tok.length == 4) {
            int y = tok.intValue;
            if (y >= 1920 && y <= 2035) {
                if (nums && nums->year == 0) nums->year = y;
                hitStop = YES;
                continue;
            }
        }
        if (titleParts.count > 0 && IsMediaNoiseToken(tok)) {
            hitStop = YES;
            continue;
        }
        if ([tok isEqualToString:LPS("-")] && titleParts.count > 0) continue;
        [titleParts addObject:tok];
    }
    return [titleParts componentsJoinedByString:LPS(" ")];
}

static void LPSearchOnlineSubtitles(NSString *queryOverride, NSString *videoPath, NSString *langFilter3, NSInteger videoFpsMilli,
                                    void (^completion)(NSArray<LPOnlineSubResult *> *results, NSString *matchedTitle, NSString *errorMsg)) {
    NSString *rawInput = queryOverride.length ? queryOverride : videoPath.lastPathComponent;
    NSString *trimmed = [rawInput stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    LPParsedMediaNums nums = {0, 0, 0};
    NSMutableSet<NSString *> *relTokens = [NSMutableSet set];
    if (videoPath.length) LPParseMediaQuery(videoPath.lastPathComponent, NULL, relTokens);
    NSString *cleanTitle = LPParseMediaQuery(trimmed, &nums, relTokens);

    // Allow direct IMDb ID entry like "tt0133093" or "tt0903747 S01E01"
    NSString *directImdb = nil;
    NSRegularExpression *ttRx = [NSRegularExpression regularExpressionWithPattern:LPS("\\b(tt\\d{6,9})\\b") options:0 error:nil];
    NSTextCheckingResult *ttm = [ttRx firstMatchInString:trimmed options:0 range:NSMakeRange(0, trimmed.length)];
    if (ttm) directImdb = [trimmed substringWithRange:[ttm rangeAtIndex:1]];

    if (!directImdb.length && !cleanTitle.length) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(@[], nil, LPS("Enter a movie or show title to search")); });
        return;
    }

    uint64_t fileSize = 0;
    NSString *osHash = LPComputeOpenSubtitlesHash(videoPath, &fileSize);
    NSString *origFile = videoPath.lastPathComponent ?: LPS("");
    NSString *prefLang = langFilter3.length ? langFilter3 : LPDefaultSubtitleLang3();
    BOOL isSeries = (nums.season > 0 && nums.episode > 0);

    void (^fetchSubsForImdb)(NSString *, NSString *) = ^(NSString *imdbId, NSString *imdbLabel) {
        NSString *kind = isSeries ? LPS("series") : LPS("movie");
        NSString *idSeg = isSeries ? LPFmt("%@:%d:%d", imdbId, nums.season, nums.episode) : imdbId;
        NSMutableArray<NSString *> *extras = [NSMutableArray array];
        if (osHash.length) [extras addObject:LPFmt("videoHash=%@", osHash)];
        if (fileSize > 0) [extras addObject:LPFmt("videoSize=%llu", fileSize)];
        if (origFile.length) {
            NSString *encFn = [origFile stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLQueryAllowedCharacterSet];
            if (encFn.length) [extras addObject:LPFmt("filename=%@", encFn)];
        }
        NSString *urlStr = extras.count
            ? LPFmt("https://opensubtitles-v3.strem.io/subtitles/%@/%@/%@.json", kind, idSeg, [extras componentsJoinedByString:LPS("&")])
            : LPFmt("https://opensubtitles-v3.strem.io/subtitles/%@/%@.json", kind, idSeg);
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]];
        req.timeoutInterval = 10.0;
        [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
            if (err || !data.length) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completion(@[], imdbLabel, err ? err.localizedDescription : LPS("Subtitle service unavailable"));
                });
                return;
            }
            NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSArray *subs = [json isKindOfClass:NSDictionary.class] ? json[LPS("subtitles")] : nil;
            if (![subs isKindOfClass:NSArray.class]) {
                dispatch_async(dispatch_get_main_queue(), ^{ completion(@[], imdbLabel, LPS("No subtitles found")); });
                return;
            }
            NSMutableArray<LPOnlineSubResult *> *out = [NSMutableArray arrayWithCapacity:subs.count];
            NSMutableSet<NSString *> *seenURLs = [NSMutableSet set];
            for (NSDictionary *d in subs) {
                if (![d isKindOfClass:NSDictionary.class]) continue;
                NSString *dl = [d[LPS("url")] isKindOfClass:NSString.class] ? d[LPS("url")] : nil;
                NSString *l3 = [d[LPS("lang")] isKindOfClass:NSString.class] ? [d[LPS("lang")] lowercaseString] : LPS("und");
                if (!dl.length || [seenURLs containsObject:dl]) continue;
                if (langFilter3.length && ![l3 isEqualToString:langFilter3] &&
                    !([langFilter3 isEqualToString:LPS("por")] && [l3 isEqualToString:LPS("pob")])) continue;
                [seenURLs addObject:dl];

                NSString *lName = nil, *lBcp = nil;
                BOOL hasLang = FindSubLangByCode(l3, NULL, &lBcp, &lName);
                LPOnlineSubResult *r = [LPOnlineSubResult new];
                r.subId = [d[LPS("id")] isKindOfClass:NSString.class] ? d[LPS("id")] : LPS("");
                r.downloadURL = dl;
                r.lang3 = l3;
                r.langName = hasLang ? lName : l3.uppercaseString;
                r.bcp47 = hasLang ? lBcp : l3;
                r.fileName = [d[LPS("subtitleFileName")] isKindOfClass:NSString.class] ? d[LPS("subtitleFileName")] : LPS("");
                r.releaseName = [d[LPS("movieReleaseName")] isKindOfClass:NSString.class] ? d[LPS("movieReleaseName")] : LPS("");
                r.releaseGroup = [d[LPS("releaseGroup")] isKindOfClass:NSString.class] ? d[LPS("releaseGroup")] : LPS("");
                r.releaseFormat = [d[LPS("releaseFormat")] isKindOfClass:NSString.class] ? d[LPS("releaseFormat")] : LPS("");
                r.fpsMilli = [d[LPS("fpsMilli")] respondsToSelector:@selector(integerValue)] ? [d[LPS("fpsMilli")] integerValue] : 0;
                NSString *m = [d[LPS("m")] isKindOfClass:NSString.class] ? d[LPS("m")] : LPS("");
                r.isHashMatch = [m isEqualToString:LPS("h")];

                NSInteger sc = 0;
                if (r.isHashMatch) sc += 1000;
                if ([l3 isEqualToString:prefLang]) sc += 500;
                if (videoFpsMilli > 0 && r.fpsMilli > 0 && labs(r.fpsMilli - videoFpsMilli) <= 120) sc += 250;
                NSString *hay = LPFmt("%@ %@ %@", r.fileName, r.releaseName, r.releaseGroup).lowercaseString;
                if (r.releaseGroup.length >= 2 && [relTokens containsObject:r.releaseGroup.lowercaseString]) {
                    sc += 350; r.isReleaseMatch = YES;
                }
                int overlap = 0;
                for (NSString *tk in relTokens) {
                    if (tk.length >= 3 && [hay containsString:tk]) overlap++;
                }
                sc += MIN(overlap, 6) * 40;
                if (overlap >= 3) r.isReleaseMatch = YES;
                r.score = sc;
                [out addObject:r];
            }
            [out sortUsingComparator:^NSComparisonResult(LPOnlineSubResult *a, LPOnlineSubResult *b) {
                if (a.score != b.score) return a.score > b.score ? NSOrderedAscending : NSOrderedDescending;
                return [a.fileName caseInsensitiveCompare:b.fileName];
            }];
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(out, imdbLabel, out.count ? nil : LPS("No matching subtitles found"));
            });
        }] resume];
    };

    if (directImdb.length) {
        fetchSubsForImdb(directImdb, directImdb);
        return;
    }

    NSString *qText = nums.year > 0 ? LPFmt("%@ %d", cleanTitle, nums.year) : cleanTitle;
    NSString *encQ = [qText stringByAddingPercentEncodingWithAllowedCharacters:NSCharacterSet.URLPathAllowedCharacterSet];
    NSString *imdbURL = LPFmt("https://v3.sg.media-imdb.com/suggestion/x/%@.json", encQ);
    NSMutableURLRequest *ireq = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:imdbURL]];
    ireq.timeoutInterval = 8.0;
    [[NSURLSession.sharedSession dataTaskWithRequest:ireq completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err || !data.length) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(@[], nil, err ? err.localizedDescription : LPS("Couldn’t reach subtitle lookup"));
            });
            return;
        }
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        NSArray *items = [json isKindOfClass:NSDictionary.class] ? json[LPS("d")] : nil;
        NSDictionary *best = nil;
        NSInteger bestScore = -99999;
        for (NSDictionary *it in items) {
            if (![it isKindOfClass:NSDictionary.class]) continue;
            NSString *iid = [it[LPS("id")] isKindOfClass:NSString.class] ? it[LPS("id")] : nil;
            if (![iid hasPrefix:LPS("tt")]) continue;
            NSString *qid = [it[LPS("qid")] isKindOfClass:NSString.class] ? it[LPS("qid")] : LPS("");
            int y = [it[LPS("y")] respondsToSelector:@selector(intValue)] ? [it[LPS("y")] intValue] : 0;
            NSInteger sc = 0;
            BOOL itemIsSeries = [qid isEqualToString:LPS("tvSeries")] || [qid isEqualToString:LPS("tvMiniSeries")];
            BOOL itemIsMovie = [qid isEqualToString:LPS("movie")] || [qid isEqualToString:LPS("tvMovie")];
            if (isSeries && itemIsSeries) sc += 300;
            else if (!isSeries && itemIsMovie) sc += 300;
            if (nums.year > 0 && y == nums.year) sc += 250;
            else if (nums.year > 0 && y > 0 && abs(y - nums.year) <= 1) sc += 100;
            NSString *lbl = [it[LPS("l")] isKindOfClass:NSString.class] ? it[LPS("l")] : LPS("");
            if ([lbl.lowercaseString isEqualToString:cleanTitle.lowercaseString]) sc += 200;
            if (!best || sc > bestScore) { best = it; bestScore = sc; }
        }
        if (!best) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(@[], nil, LPFmt("No IMDb match for “%@”", cleanTitle)); });
            return;
        }
        NSString *iid = best[LPS("id")];
        NSString *title = best[LPS("l")] ?: cleanTitle;
        int y = [best[LPS("y")] respondsToSelector:@selector(intValue)] ? [best[LPS("y")] intValue] : 0;
        NSString *label = isSeries ? LPFmt("%@ S%02dE%02d", title, nums.season, nums.episode)
                                   : (y > 0 ? LPFmt("%@ (%d)", title, y) : title);
        fetchSubsForImdb(iid, label);
    }] resume];
}

static void LPDownloadOnlineSubtitle(LPOnlineSubResult *res, NSString *videoPath, BOOL saveNextToVideo,
                                     void (^completion)(NSArray<LPSubCue *> *cues, NSString *savedPath, NSString *errorMsg)) {
    if (!res.downloadURL.length) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(@[], nil, LPS("Invalid subtitle URL")); });
        return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:res.downloadURL]];
    req.timeoutInterval = 12.0;
    [[NSURLSession.sharedSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err || !data.length) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(@[], nil, err ? err.localizedDescription : LPS("Download failed"));
            });
            return;
        }
        NSArray<LPSubCue *> *cues = ParseSubtitlesFromData(data);
        if (!cues.count) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(@[], nil, LPS("Couldn’t parse downloaded subtitle")); });
            return;
        }
        // Cache silently by OpenSubtitles hash so reopening this video auto-loads it offline!
        NSString *hash = LPComputeOpenSubtitlesHash(videoPath, NULL);
        NSString *cacheDir = LPSubtitleCacheDir();
        if (hash.length && cacheDir.length) {
            NSString *srtPath = [cacheDir stringByAppendingPathComponent:LPFmt("%@.srt", hash)];
            NSString *metaPath = [cacheDir stringByAppendingPathComponent:LPFmt("%@.meta", hash)];
            [data writeToFile:srtPath atomically:YES];
            NSString *meta = LPFmt("%@|%LPS(", res.langName ?: LPS(")Subtitles"), res.bcp47 ?: LPS("en"));
            [meta writeToFile:metaPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
        NSString *saved = nil;
        if (saveNextToVideo && videoPath.length && !LPIsPhotoURI(videoPath) && !LPIsStreamURL(videoPath)) {
            NSString *stem = videoPath.stringByDeletingPathExtension;
            NSString *dst = LPFmt("%@.%@.srt", stem, res.bcp47.length ? res.bcp47 : LPS("en"));
            if ([data writeToFile:dst atomically:YES]) saved = dst;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(cues, saved, nil); });
    }] resume];
}

LP_DIRECT_MEMBERS
@interface LPSubtitleSearchSheet : NSObject <NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate>
@property (nonatomic) NSWindow *sheet;
@property (nonatomic) NSWindow *parentWindow;
@property (nonatomic) NSString *videoPath;
@property (nonatomic) NSInteger videoFpsMilli;
@property (nonatomic, copy) void (^onPick)(NSArray<LPSubCue *> *cues, LPOnlineSubResult *res, NSString *savedPath);
- (void)presentOnWindow:(NSWindow *)parent forPath:(NSString *)path;
@end

@implementation LPSubtitleSearchSheet {
    NSSearchField *_queryField;
    NSPopUpButton *_langPopup;
    NSProgressIndicator *_spinner;
    NSTextField *_statusLabel;
    NSTableView *_table;
    NSButton *_saveNextCheck;
    NSButton *_useBtn;
    NSArray<LPOnlineSubResult *> *_results;
    uint64_t _searchGen;
    BOOL _downloading;
}

- (NSString *)selectedLang3 {
    NSInteger idx = _langPopup.indexOfSelectedItem;
    if (idx <= 0) return LPS(""); // All Languages
    NSString *iso3 = nil;
    if (LookupSubLangRow((NSUInteger)(idx - 1), &iso3, NULL, NULL) && iso3.length) return iso3;
    return LPS("eng");
}

- (void)presentOnWindow:(NSWindow *)parent forPath:(NSString *)path {
    _parentWindow = parent;
    _videoPath = path;
    _results = @[];

    NSRect f = NSMakeRect(0, 0, 560, 420);
    _sheet = [[NSWindow alloc] initWithContentRect:f
                                         styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                                           backing:NSBackingStoreBuffered defer:NO];
    _sheet.title = LPS("Search Subtitles Online");
    NSView *cv = _sheet.contentView;

    _queryField = [[NSSearchField alloc] initWithFrame:NSMakeRect(16, 374, 316, 28)];
    _queryField.placeholderString = LPS("Movie or show title (e.g. Breaking Bad S01E01)");
    _queryField.target = self;
    _queryField.action = @selector(runSearch:);
    LPParsedMediaNums nums = {0, 0, 0};
    NSString *autoTitle = LPParseMediaQuery(path.lastPathComponent, &nums, nil);
    if (nums.season > 0 && nums.episode > 0) _queryField.stringValue = LPFmt("%@ S%02dE%02d", autoTitle, nums.season, nums.episode);
    else if (nums.year > 0) _queryField.stringValue = LPFmt("%@ %d", autoTitle, nums.year);
    else _queryField.stringValue = autoTitle.length ? autoTitle : path.lastPathComponent.stringByDeletingPathExtension;
    [cv addSubview:_queryField];

    _langPopup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(340, 375, 130, 26) pullsDown:NO];
    [_langPopup addItemWithTitle:LPS("All Languages")];
    NSString *defLang = LPDefaultSubtitleLang3();
    NSInteger selIdx = 1;
    NSString *rIso = nil, *rNm = nil;
    for (NSUInteger i = 0; LookupSubLangRow(i, &rIso, NULL, &rNm); i++) {
        [_langPopup addItemWithTitle:rNm];
        if ([defLang isEqualToString:rIso]) selIdx = (NSInteger)(i + 1);
    }
    [_langPopup selectItemAtIndex:selIdx];
    _langPopup.target = self;
    _langPopup.action = @selector(langChanged:);
    [cv addSubview:_langPopup];

    NSButton *searchBtn = [NSButton buttonWithTitle:LPS("Search") target:self action:@selector(runSearch:)];
    searchBtn.frame = NSMakeRect(476, 372, 68, 32);
    [cv addSubview:searchBtn];

    _spinner = [[NSProgressIndicator alloc] initWithFrame:NSMakeRect(18, 344, 16, 16)];
    _spinner.style = NSProgressIndicatorStyleSpinning;
    _spinner.controlSize = NSControlSizeSmall;
    _spinner.displayedWhenStopped = NO;
    [cv addSubview:_spinner];

    _statusLabel = [NSTextField labelWithString:LPS("Searching OpenSubtitles…")];
    _statusLabel.font = [NSFont systemFontOfSize:12 weight:NSFontWeightMedium];
    _statusLabel.textColor = NSColor.secondaryLabelColor;
    _statusLabel.frame = NSMakeRect(40, 344, 504, 16);
    [cv addSubview:_statusLabel];

    NSScrollView *sv = [[NSScrollView alloc] initWithFrame:NSMakeRect(16, 54, 528, 282)];
    sv.hasVerticalScroller = YES;
    sv.borderType = NSBezelBorder;
    _table = [[NSTableView alloc] initWithFrame:sv.bounds];
    _table.headerView = nil;
    _table.rowHeight = 42;
    _table.usesAlternatingRowBackgroundColors = YES;
    _table.dataSource = self;
    _table.delegate = self;
    _table.target = self;
    _table.doubleAction = @selector(useSelected:);
    NSTableColumn *col = [[NSTableColumn alloc] initWithIdentifier:LPS("sub")];
    col.width = 510;
    [_table addTableColumn:col];
    sv.documentView = _table;
    [cv addSubview:sv];

    _saveNextCheck = [NSButton checkboxWithTitle:LPS("Save .srt next to video") target:nil action:NULL];
    _saveNextCheck.frame = NSMakeRect(16, 16, 200, 22);
    _saveNextCheck.state = [NSUserDefaults.standardUserDefaults boolForKey:LPS("onlineSubtitlesSaveDisk")] ? NSControlStateValueOn : NSControlStateValueOff;
    [cv addSubview:_saveNextCheck];

    NSButton *cancelBtn = [NSButton buttonWithTitle:LPS("Cancel") target:self action:@selector(cancelSheet:)];
    cancelBtn.keyEquivalent = LPS("\033");
    cancelBtn.frame = NSMakeRect(362, 12, 82, 32);
    [cv addSubview:cancelBtn];

    _useBtn = [NSButton buttonWithTitle:LPS("Use Subtitle") target:self action:@selector(useSelected:)];
    _useBtn.keyEquivalent = LPS("\r");
    _useBtn.bezelColor = NSColor.controlAccentColor;
    _useBtn.enabled = NO;
    _useBtn.frame = NSMakeRect(448, 12, 98, 32);
    [cv addSubview:_useBtn];

    [parent beginSheet:_sheet completionHandler:^(NSModalResponse r) {
        // Keep strong reference alive until sheet finishes via closure capture of self.
        (void)self;
    }];
    [self runSearch:nil];
}

- (void)langChanged:(id)sender {
    NSString *l3 = [self selectedLang3];
    if (l3.length) [NSUserDefaults.standardUserDefaults setObject:l3 forKey:LPS("onlineSubtitlesLang")];
    [self runSearch:nil];
}

- (void)runSearch:(id)sender {
    uint64_t gen = ++_searchGen;
    [_spinner startAnimation:nil];
    _statusLabel.stringValue = LPS("Searching OpenSubtitles…");
    _results = @[];
    [_table reloadData];
    _useBtn.enabled = NO;
    NSString *q = _queryField.stringValue;
    NSString *l3 = [self selectedLang3];
    LPSearchOnlineSubtitles(q, _videoPath, l3, _videoFpsMilli, ^(NSArray<LPOnlineSubResult *> *results, NSString *matchedTitle, NSString *errorMsg) {
        if (self->_searchGen != gen) return;
        [self->_spinner stopAnimation:nil];
        self->_results = results ?: @[];
        [self->_table reloadData];
        if (self->_results.count > 0) {
            [self->_table selectRowIndexes:[NSIndexSet indexSetWithIndex:0] byExtendingSelection:NO];
            self->_useBtn.enabled = YES;
            self->_statusLabel.stringValue = matchedTitle.length
                ? LPFmt("%@ · %lu subtitles", matchedTitle, (unsigned long)self->_results.count)
                : LPFmt("%lu subtitles found", (unsigned long)self->_results.count);
        } else {
            self->_statusLabel.stringValue = errorMsg ?: LPS("No subtitles found — try editing the title");
        }
    });
}

- (void)cancelSheet:(id)sender {
    [_parentWindow endSheet:_sheet returnCode:NSModalResponseCancel];
}

- (void)useSelected:(id)sender {
    if (_downloading) return;
    NSInteger row = _table.selectedRow;
    if (row < 0 || (NSUInteger)row >= _results.count) return;
    LPOnlineSubResult *res = _results[(NSUInteger)row];
    BOOL saveDisk = (_saveNextCheck.state == NSControlStateValueOn);
    [NSUserDefaults.standardUserDefaults setBool:saveDisk forKey:LPS("onlineSubtitlesSaveDisk")];
    _downloading = YES;
    _useBtn.enabled = NO;
    [_spinner startAnimation:nil];
    _statusLabel.stringValue = LPS("Downloading subtitle…");
    LPDownloadOnlineSubtitle(res, _videoPath, saveDisk, ^(NSArray<LPSubCue *> *cues, NSString *savedPath, NSString *errorMsg) {
        self->_downloading = NO;
        [self->_spinner stopAnimation:nil];
        if (cues.count && self.onPick) {
            self.onPick(cues, res, savedPath);
            [self->_parentWindow endSheet:self->_sheet returnCode:NSModalResponseOK];
        } else {
            self->_useBtn.enabled = YES;
            self->_statusLabel.stringValue = errorMsg ?: LPS("Couldn’t download subtitle");
        }
    });
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tv { return (NSInteger)_results.count; }

- (void)tableViewSelectionDidChange:(NSNotification *)n {
    _useBtn.enabled = !_downloading && (_table.selectedRow >= 0 && (NSUInteger)_table.selectedRow < _results.count);
}

- (NSView *)tableView:(NSTableView *)tv viewForTableColumn:(NSTableColumn *)col row:(NSInteger)row {
    LPOnlineSubResult *r = _results[(NSUInteger)row];
    NSTableCellView *cell = [tv makeViewWithIdentifier:LPS("subCell") owner:self];
    if (!cell) {
        cell = [[NSTableCellView alloc] initWithFrame:NSMakeRect(0, 0, 510, 42)];
        cell.identifier = LPS("subCell");
        NSTextField *t = [NSTextField labelWithString:LPS("")];
        t.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
        t.lineBreakMode = NSLineBreakByTruncatingMiddle;
        t.tag = 1;
        t.frame = NSMakeRect(8, 20, 492, 18);
        t.autoresizingMask = NSViewWidthSizable;
        [cell addSubview:t];
        NSTextField *s = [NSTextField labelWithString:LPS("")];
        s.font = [NSFont systemFontOfSize:11 weight:NSFontWeightRegular];
        s.textColor = NSColor.secondaryLabelColor;
        s.lineBreakMode = NSLineBreakByTruncatingTail;
        s.tag = 2;
        s.frame = NSMakeRect(8, 4, 492, 15);
        s.autoresizingMask = NSViewWidthSizable;
        [cell addSubview:s];
    }
    NSTextField *t = [cell viewWithTag:1];
    NSTextField *s = [cell viewWithTag:2];
    t.stringValue = r.fileName.length ? r.fileName : (r.releaseName.length ? r.releaseName : r.langName);
    NSMutableArray<NSString *> *meta = [NSMutableArray array];
    [meta addObject:r.langName];
    if (r.isHashMatch) [meta addObject:LPS("Exact Hash Match")];
    else if (r.isReleaseMatch) [meta addObject:LPS("Release Match")];
    if (r.releaseFormat.length) [meta addObject:r.releaseFormat];
    if (r.releaseGroup.length) [meta addObject:r.releaseGroup];
    if (r.fpsMilli > 0) [meta addObject:LPFmt("%.2f fps", (double)r.fpsMilli / 1000.0)];
    s.stringValue = [meta componentsJoinedByString:LPS("  ·  ")];
    s.textColor = r.isHashMatch ? NSColor.systemGreenColor : NSColor.secondaryLabelColor;
    return cell;
}
@end

#pragma mark - Blood-Demuxed Unified Hardware Engine (MKV / WebM / TS / AVI / FLV / Ogg)

LP_DIRECT_MEMBERS
@interface LPMediaEngine : NSObject <AVPictureInPictureSampleBufferPlaybackDelegate>
@property (nonatomic, readonly) AVSampleBufferDisplayLayer *displayLayer;
@property (nonatomic, readonly) double duration;
@property (nonatomic, readonly) BOOL hasVideo;
@property (nonatomic, readonly) CGSize videoSize;
@property (nonatomic, readonly) NSArray<LPMediaTrackInfo *> *audioTracks;
@property (nonatomic, readonly) NSArray<LPMediaTrackInfo *> *subtitleTracks;
@property (nonatomic, readonly) NSArray<LPChapter *> *chapters;
@property (nonatomic, readonly) NSString *audioSummary;
@property (nonatomic) uint64_t activeAudioTrack;
@property (nonatomic) uint64_t activeSubtitleTrack;
@property (nonatomic) BOOL loop;
@property (nonatomic) float rate;
@property (nonatomic) float volume;
@property (nonatomic) BOOL muted;
@property (nonatomic, copy) void (^onEOF)(void);
- (BOOL)openPath:(NSString *)path;
- (void)play;
- (void)pause;
- (BOOL)isPlaying;
- (double)currentTime;
- (void)seekToSeconds:(double)seconds;
- (void)stepFrameForward;
- (void)selectAudioTrack:(uint64_t)trackNum;
- (void)selectSubtitleTrack:(uint64_t)trackNum;
- (NSString *)embeddedSubtitleAtMs:(int64_t)ms;
- (CGImageRef)copyFrameAtCurrentTime CF_RETURNS_RETAINED;
- (void)close;
- (NSInteger)videoFpsMilli;
- (LPMediaTrackInfo *)trackWithNumber:(uint64_t)num;
- (void)startPump;
- (void)pumpPackets;
@end

@implementation LPMediaEngine {
    NSString *_path;
    int _fd;
    const uint8_t *_bytes;
    size_t _fileLen;
    uint64_t _demux;
    uint8_t *_scratch;
    size_t _scratchCap;
    NSArray<LPMediaTrackInfo *> *_allTracks;
    LPMediaTrackInfo *_videoTrack;
    CMVideoFormatDescriptionRef _videoFmt;
    CMAudioFormatDescriptionRef _audioFmt;
    AVSampleBufferRenderSynchronizer *_sync;
    AVSampleBufferAudioRenderer *_audio;
    LPDemuxThread *_demuxThread;
    _Atomic BOOL _pumpQueued;
    BOOL _eof, _eofSignaled, _playing, _closed;
    int64_t _lastPtsNs;
    NSMutableArray<LPSubCue *> *_embeddedSubs;
    dispatch_source_t _pumpTimer;
}

- (instancetype)init {
    if ((self = [super init])) {
        _fd = -1;
        _rate = 1.0f;
        _volume = 1.0f;
        _scratchCap = 2 * 1024 * 1024;
        _scratch = malloc(_scratchCap);
        _displayLayer = [AVSampleBufferDisplayLayer layer];
        _displayLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        _demuxThread = [LPDemuxThread new];
        _embeddedSubs = [NSMutableArray array];
    }
    return self;
}

- (void)dealloc {
    [self close];
    [_demuxThread stop];
    free(_scratch);
}

- (BOOL)openPath:(NSString *)path {
    [self close];
    _path = path;
    _closed = NO;
    if (!MMapFile(path, &_fd, &_bytes, &_fileLen)) return NO;
    __block int64_t durNs = 0;
    __block NSArray<LPChapter *> *chaps = nil;
    __block NSArray<LPMediaTrackInfo *> *allT = nil;
    LPRunSync(_demuxThread, ^{
        self->_demux = redroom_media_open(self->_bytes, self->_fileLen);
        if (self->_demux) allT = ReadMediaInfo(self->_demux, self->_bytes, self->_fileLen, &durNs, &chaps);
    });
    if (!_demux) { [self close]; return NO; }

    _allTracks = allT;
    _duration = durNs > 0 ? (double)durNs / 1e9 : 0.0;
    _chapters = chaps ?: @[];

    NSMutableArray<LPMediaTrackInfo *> *auds = [NSMutableArray array];
    NSMutableArray<LPMediaTrackInfo *> *subs = [NSMutableArray array];
    for (LPMediaTrackInfo *t in _allTracks) {
        if (t.kind == 1 && (!_videoTrack || t.isDefault)) _videoTrack = t;
        else if (t.kind == 2) [auds addObject:t];
        else if (t.kind == 17) [subs addObject:t];
    }
    _audioTracks = auds;
    _subtitleTracks = subs;

    if (_videoTrack) {
        const uint8_t *firstFrame = NULL; size_t firstLen = 0;
        __block NSData *vp9Copy = nil;
        if ([_videoTrack.codecID isEqualToString:LPS("V_VP9")] && !_videoTrack.codecPrivate.length) {
            LPRunSync(_demuxThread, ^{
                LPMkvPacket peek;
                while (redroom_media_next(self->_demux, self->_bytes, self->_fileLen, &peek, self->_scratch, self->_scratchCap)) {
                    const uint8_t *p = PacketPtr(&peek, self->_bytes, self->_fileLen, self->_scratch, self->_scratchCap);
                    if (peek.track_num == self->_videoTrack.number && peek.length && p) {
                        vp9Copy = [NSData dataWithBytes:p length:MIN((size_t)16, (size_t)peek.length)];
                        break;
                    }
                }
                redroom_media_seek(self->_demux, self->_bytes, self->_fileLen, 0);
            });
            firstFrame = vp9Copy.bytes; firstLen = vp9Copy.length;
        }
        _videoFmt = CreateVideoFormat(_videoTrack, firstFrame, firstLen);
        if (_videoFmt) {
            CMVideoDimensions dim = CMVideoFormatDescriptionGetDimensions(_videoFmt);
            if (dim.width > 0 && dim.height > 0) _videoSize = CGSizeMake(dim.width, dim.height);
        }
        if (_videoSize.width <= 0 && _videoTrack.width > 0 && _videoTrack.height > 0) {
            _videoSize = CGSizeMake(_videoTrack.displayWidth ?: _videoTrack.width,
                                    _videoTrack.displayHeight ?: _videoTrack.height);
        }
    }

    LPMediaTrackInfo *defAudio = nil;
    for (LPMediaTrackInfo *a in auds) if (!defAudio || a.isDefault) defAudio = a;
    if (defAudio) {
        _audioFmt = CreateAudioFormat(defAudio);
        if (_audioFmt) {
            _activeAudioTrack = defAudio.number;
            NSString *codec = [defAudio.codecID hasPrefix:LPS("A_")] ? [defAudio.codecID substringFromIndex:2] : defAudio.codecID;
            BOOL lossless = [defAudio.codecID isEqualToString:LPS("A_FLAC")] ||
                            [defAudio.codecID isEqualToString:LPS("A_ALAC")] ||
                            [defAudio.codecID hasPrefix:LPS("A_PCM/")];
            NSMutableArray<NSString *> *parts = [NSMutableArray array];
            if (codec.length) [parts addObject:codec];
            if (defAudio.bitDepth >= 8) [parts addObject:LPFmt("%u-bit", defAudio.bitDepth)];
            [parts addObject:LPFmt("%.1f kHz", (defAudio.sampleRate ?: 48000.0) / 1000.0)];
            [parts addObject:LPFmt("%uch", defAudio.channels ?: 2)];
            if (lossless) [parts addObject:LPS("Lossless")];
            _audioSummary = [parts componentsJoinedByString:LPS("  ·  ")];
        }
    }
    if (!_videoFmt && !_audioFmt) { [self close]; return NO; }
    for (LPMediaTrackInfo *s in subs) if (s.isDefault) { _activeSubtitleTrack = s.number; break; }

    _sync = [AVSampleBufferRenderSynchronizer new];
    if (_videoFmt) [_sync addRenderer:_displayLayer];
    if (_audioFmt) {
        _audio = [AVSampleBufferAudioRenderer new];
        _audio.muted = _muted;
        _audio.volume = _volume;
        [_sync addRenderer:_audio];
    }
    [_sync setRate:0.0f time:kCMTimeZero];

    _eof = NO; _eofSignaled = NO; _lastPtsNs = 0;
    [self startPump];
    return YES;
}

- (BOOL)hasVideo { return _videoFmt != NULL; }
- (NSInteger)videoFpsMilli {
    if (_videoTrack && _videoTrack.defaultDurationNs > 0) {
        return (NSInteger)llround(1e12 / (double)_videoTrack.defaultDurationNs);
    }
    return 0;
}

- (LPMediaTrackInfo *)trackWithNumber:(uint64_t)num {
    for (LPMediaTrackInfo *t in _allTracks) if (t.number == num) return t;
    return nil;
}

- (void)startPump {
    if (_pumpTimer) { dispatch_source_cancel(_pumpTimer); _pumpTimer = nil; }
    __weak LPMediaEngine *weakSelf = self;
    _pumpTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
    dispatch_source_set_timer(_pumpTimer, DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC, 5 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(_pumpTimer, ^{
        LPMediaEngine *s = weakSelf;
        if (!s || s->_closed) return;
        if (atomic_exchange(&s->_pumpQueued, YES)) return;
        LPRunAsync(s->_demuxThread, ^{
            atomic_store(&s->_pumpQueued, NO);
            [s pumpPackets];
        });
    });
    dispatch_resume(_pumpTimer);
}

- (void)pumpPackets {
    if (_closed || !_demux) return;
    double cur = CMTimeGetSeconds(_sync.currentTime);
    if (!isfinite(cur) || cur < 0) cur = 0;
    if (_eof) {
        if (!_eofSignaled && _playing && _duration > 0 && cur >= _duration - 0.12) {
            _eofSignaled = YES;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_loop) { [self seekToSeconds:0]; [self play]; }
                else if (self->_onEOF) self->_onEOF();
            });
        }
        return;
    }
    if (!_playing && _lastPtsNs > (int64_t)((cur + 0.15) * 1e9)) return;
    int64_t targetAheadNs = (int64_t)((cur + (_playing ? 2.2 : 0.15)) * 1e9);
    int burst = 0;
    while (burst < 48 && !_eof && !_closed) {
        BOOL vReady = _videoFmt && _displayLayer.isReadyForMoreMediaData;
        BOOL aReady = _audio && _audio.isReadyForMoreMediaData;
        if (!vReady && !aReady) break;
        if (_lastPtsNs > targetAheadNs && burst > 0) break;

        LPMkvPacket pkt;
        if (!redroom_media_next(_demux, _bytes, _fileLen, &pkt, _scratch, _scratchCap)) {
            _eof = YES;
            break;
        }
        const uint8_t *p = PacketPtr(&pkt, _bytes, _fileLen, _scratch, _scratchCap);
        if (!pkt.length || !p) continue;
        burst++;

        if (_videoFmt && pkt.track_num == _videoTrack.number) {
            _lastPtsNs = pkt.pts_ns;
            CMBlockBufferRef bb = NULL;
            if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, (size_t)pkt.length,
                    kCFAllocatorDefault, NULL, 0, (size_t)pkt.length, 0, &bb) == noErr && bb) {
                CMBlockBufferReplaceDataBytes(p, bb, 0, (size_t)pkt.length);
                CMSampleTimingInfo ti = {
                    .duration = pkt.duration_ns > 0 ? CMTimeMake(pkt.duration_ns, 1000000000) : kCMTimeInvalid,
                    .presentationTimeStamp = CMTimeMake(pkt.pts_ns, 1000000000),
                    .decodeTimeStamp = kCMTimeInvalid,
                };
                size_t sz = (size_t)pkt.length;
                CMSampleBufferRef sb = NULL;
                if (CMSampleBufferCreateReady(kCFAllocatorDefault, bb, _videoFmt, 1, 1, &ti, 1, &sz, &sb) == noErr && sb) {
                    if (!(pkt.flags & 1)) {
                        CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sb, true);
                        if (att && CFArrayGetCount(att) > 0)
                            CFDictionarySetValue((CFMutableDictionaryRef)CFArrayGetValueAtIndex(att, 0),
                                                 kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
                    }
                    [_displayLayer enqueueSampleBuffer:sb];
                    CFRelease(sb);
                }
                CFRelease(bb);
            }
        } else if (_audio && _audioFmt && pkt.track_num == _activeAudioTrack) {
            if (!_videoFmt) _lastPtsNs = pkt.pts_ns;
            CMBlockBufferRef bb = NULL;
            if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, (size_t)pkt.length,
                    kCFAllocatorDefault, NULL, 0, (size_t)pkt.length, 0, &bb) == noErr && bb) {
                CMBlockBufferReplaceDataBytes(p, bb, 0, (size_t)pkt.length);
                AudioStreamPacketDescription aspd = { .mStartOffset = 0, .mVariableFramesInPacket = 0, .mDataByteSize = (UInt32)pkt.length };
                CMSampleBufferRef sb = NULL;
                if (CMAudioSampleBufferCreateReadyWithPacketDescriptions(kCFAllocatorDefault, bb, _audioFmt, 1,
                        CMTimeMake(pkt.pts_ns, 1000000000), &aspd, &sb) == noErr && sb) {
                    [_audio enqueueSampleBuffer:sb];
                    CFRelease(sb);
                }
                CFRelease(bb);
            }
        } else if (_activeSubtitleTrack && pkt.track_num == _activeSubtitleTrack) {
            LPMediaTrackInfo *st = [self trackWithNumber:pkt.track_num];
            BOOL isAss = [st.codecID containsString:LPS("ASS")] || [st.codecID containsString:LPS("SSA")];
            NSString *txt = CleanSubtitleBytes(p, (size_t)pkt.length, isAss);
            if (txt.length) {
                int64_t sMs = pkt.pts_ns / 1000000;
                int64_t dMs = pkt.duration_ns > 0 ? (pkt.duration_ns / 1000000) : 3000;
                LPSubCue *cue = [LPSubCue new];
                cue.startMs = sMs; cue.endMs = sMs + dMs; cue.text = txt;
                @synchronized (_embeddedSubs) {
                    [_embeddedSubs addObject:cue];
                    if (_embeddedSubs.count > 120) [_embeddedSubs removeObjectAtIndex:0];
                }
            }
        }
    }
}

- (NSString *)embeddedSubtitleAtMs:(int64_t)ms {
    @synchronized (_embeddedSubs) {
        for (NSInteger i = (NSInteger)_embeddedSubs.count - 1; i >= 0; i--) {
            LPSubCue *c = _embeddedSubs[(NSUInteger)i];
            if (ms >= c.startMs && ms <= c.endMs) return c.text;
        }
    }
    return @"";
}

- (void)play {
    if (_closed || !_sync) return;
    _playing = YES;
    _eofSignaled = NO;
    if (_audio) _audio.muted = _muted;
    _sync.rate = _rate;
    LPRunAsync(_demuxThread, ^{ [self pumpPackets]; });
}
- (void)pause {
    if (_closed || !_sync) return;
    _playing = NO;
    if (_audio) _audio.muted = YES;
    [_sync setRate:0.0f time:_sync.currentTime];
}
- (BOOL)isPlaying { return _playing && _sync.rate > 0.0f; }
- (double)currentTime {
    if (!_sync) return 0.0;
    double t = CMTimeGetSeconds(_sync.currentTime);
    return isfinite(t) ? MAX(0.0, t) : 0.0;
}
- (void)setRate:(float)rate {
    _rate = MAX(0.25f, MIN(4.0f, rate));
    if (_playing && _sync) _sync.rate = _rate;
}
- (void)setVolume:(float)volume {
    _volume = MAX(0.0f, MIN(2.0f, volume));
    if (_audio) _audio.volume = _volume;
}
- (void)setMuted:(BOOL)muted {
    _muted = muted;
    if (_audio) _audio.muted = _playing ? muted : YES;
}

- (void)seekToSeconds:(double)seconds {
    if (_closed || !_demux) return;
    double clamped = _duration > 0 ? MAX(0.0, MIN(_duration, seconds)) : MAX(0.0, seconds);
    int64_t targetNs = (int64_t)(clamped * 1e9);
    BOOL wasPlaying = _playing;
    if (_audio) _audio.muted = YES;
    _sync.rate = 0.0f;
    LPRunSync(_demuxThread, ^{
        int64_t landedNs = redroom_media_seek(self->_demux, self->_bytes, self->_fileLen, targetNs);
        self->_eof = NO; self->_eofSignaled = NO;
        self->_lastPtsNs = landedNs;
        @synchronized (self->_embeddedSubs) { [self->_embeddedSubs removeAllObjects]; }
        if (self->_videoFmt) [self->_displayLayer flush];
        [self->_audio flush];
        if (self->_audio) self->_audio.muted = wasPlaying ? self->_muted : YES;
        [self->_sync setRate:wasPlaying ? self->_rate : 0.0f time:CMTimeMake(landedNs, 1000000000)];
        [self pumpPackets];
    });
}

- (void)stepFrameForward {
    [self pause];
    double step = (_videoTrack.defaultDurationNs > 0) ? ((double)_videoTrack.defaultDurationNs / 1e9) : (1.0 / 30.0);
    [_sync setRate:0.0f time:CMTimeMakeWithSeconds([self currentTime] + step, 1000)];
}

- (void)selectAudioTrack:(uint64_t)trackNum {
    double cur = [self currentTime];
    BOOL wasPlaying = _playing;
    _sync.rate = 0.0f;
    LPRunSync(_demuxThread, ^{
        if (self->_audio) {
            [self->_audio flush];
            [self->_sync removeRenderer:self->_audio atTime:kCMTimeInvalid completionHandler:nil];
            self->_audio = nil;
        }
        if (self->_audioFmt) { CFRelease(self->_audioFmt); self->_audioFmt = NULL; }
        self->_activeAudioTrack = 0;
        LPMediaTrackInfo *t = [self trackWithNumber:trackNum];
        if (t && t.kind == 2) {
            self->_audioFmt = CreateAudioFormat(t);
            if (self->_audioFmt) {
                self->_activeAudioTrack = t.number;
                self->_audio = [AVSampleBufferAudioRenderer new];
                self->_audio.muted = self->_muted;
                self->_audio.volume = self->_volume;
                [self->_sync addRenderer:self->_audio];
            }
        }
    });
    [self seekToSeconds:cur];
    if (wasPlaying) [self play];
}

- (void)selectSubtitleTrack:(uint64_t)trackNum {
    _activeSubtitleTrack = trackNum;
    @synchronized (_embeddedSubs) { [_embeddedSubs removeAllObjects]; }
}

// AVPictureInPictureSampleBufferPlaybackDelegate
- (void)pictureInPictureController:(AVPictureInPictureController *)pip setPlaying:(BOOL)playing {
    if (playing) [self play]; else [self pause];
}
- (CMTimeRange)pictureInPictureControllerTimeRangeForPlayback:(AVPictureInPictureController *)pip {
    return CMTimeRangeMake(kCMTimeZero, CMTimeMakeWithSeconds(MAX(1.0, _duration), 600));
}
- (BOOL)pictureInPictureControllerIsPlaybackPaused:(AVPictureInPictureController *)pip { return ![self isPlaying]; }
- (void)pictureInPictureController:(AVPictureInPictureController *)pip didTransitionToRenderSize:(CMVideoDimensions)sz {}
- (void)pictureInPictureController:(AVPictureInPictureController *)pip skipByInterval:(CMTime)skip completionHandler:(void (^)(void))done {
    [self seekToSeconds:[self currentTime] + CMTimeGetSeconds(skip)];
    if (done) done();
}

- (CGImageRef)copyFrameAtCurrentTime {
    if (_closed || !_bytes || !_videoTrack || !_videoFmt) return NULL;
    double cur = [self currentTime];
    uint64_t h = redroom_media_open(_bytes, _fileLen);
    if (!h) return NULL;
    redroom_media_seek(h, _bytes, _fileLen, (int64_t)(cur * 1e9));
    LPThumbCtx ctx = { NULL };
    VTDecompressionOutputCallbackRecord cb = { ThumbDecodeCallback, &ctx };
    VTDecompressionSessionRef sess = NULL;
    size_t cap = 2 * 1024 * 1024;
    uint8_t *buf = malloc(cap);
    if (VTDecompressionSessionCreate(kCFAllocatorDefault, _videoFmt, NULL, NULL, &cb, &sess) == noErr && sess) {
        LPMkvPacket pkt;
        int64_t targetNs = (int64_t)(cur * 1e9);
        int count = 0;
        while (count < 120 && redroom_media_next(h, _bytes, _fileLen, &pkt, buf, cap)) {
            const uint8_t *p = PacketPtr(&pkt, _bytes, _fileLen, buf, cap);
            if (pkt.track_num != _videoTrack.number || !pkt.length || !p) continue;
            if (count == 0 && !(pkt.flags & 1)) continue;
            count++;
            if (ctx.image) { CGImageRelease(ctx.image); ctx.image = NULL; }
            CMBlockBufferRef bb = NULL;
            if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, (size_t)pkt.length,
                    kCFAllocatorDefault, NULL, 0, (size_t)pkt.length, 0, &bb) == noErr && bb) {
                CMBlockBufferReplaceDataBytes(p, bb, 0, (size_t)pkt.length);
                CMSampleTimingInfo ti = { .duration = kCMTimeInvalid,
                    .presentationTimeStamp = CMTimeMake(pkt.pts_ns, 1000000000), .decodeTimeStamp = kCMTimeInvalid };
                size_t sz = (size_t)pkt.length;
                CMSampleBufferRef sb = NULL;
                if (CMSampleBufferCreateReady(kCFAllocatorDefault, bb, _videoFmt, 1, 1, &ti, 1, &sz, &sb) == noErr && sb) {
                    VTDecompressionSessionDecodeFrame(sess, sb, 0, NULL, NULL);
                    VTDecompressionSessionWaitForAsynchronousFrames(sess);
                    CFRelease(sb);
                }
                CFRelease(bb);
            }
            if (pkt.pts_ns >= targetNs && ctx.image) break;
        }
        VTDecompressionSessionInvalidate(sess);
        CFRelease(sess);
    }
    free(buf);
    redroom_media_drop(h);
    return ctx.image;
}

- (void)close {
    _closed = YES;
    _playing = NO;
    if (_pumpTimer) { dispatch_source_cancel(_pumpTimer); _pumpTimer = nil; }
    LPRunSync(_demuxThread, ^{
        if (self->_demux) { redroom_media_drop(self->_demux); self->_demux = 0; }
    });
    if (_sync) {
        _sync.rate = 0.0f;
        if (_audio) { [_audio flush]; [_sync removeRenderer:_audio atTime:kCMTimeInvalid completionHandler:nil]; _audio = nil; }
        if (_videoFmt) { [_displayLayer flushAndRemoveImage]; [_sync removeRenderer:_displayLayer atTime:kCMTimeInvalid completionHandler:nil]; }
        _sync = nil;
    }
    if (_videoFmt) { CFRelease(_videoFmt); _videoFmt = NULL; }
    if (_audioFmt) { CFRelease(_audioFmt); _audioFmt = NULL; }
    if (_bytes) { munmap((void *)_bytes, _fileLen); _bytes = NULL; _fileLen = 0; }
    if (_fd >= 0) { close(_fd); _fd = -1; }
    _videoTrack = nil;
    _allTracks = nil;
}
@end

#pragma mark - Resume Position Store

static void SaveResumePosition(NSString *path, double cur, double dur) {
    if (!path.length || LPIsStreamURL(path) || dur < 60.0) return;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *map = [[ud dictionaryForKey:LPS("playbackPositions")] mutableCopy] ?: [NSMutableDictionary dictionary];
    if (cur < 5.0 || cur > dur * 0.95) [map removeObjectForKey:path];
    else {
        map[path] = @(cur);
        while (map.count > 200) [map removeObjectForKey:map.allKeys.firstObject];
    }
    [ud setObject:map forKey:LPS("playbackPositions")];
}

static double LoadResumePosition(NSString *path) {
    if (!path.length || LPIsStreamURL(path)) return 0.0;
    NSNumber *n = [NSUserDefaults.standardUserDefaults dictionaryForKey:LPS("playbackPositions")][path];
    return n ? n.doubleValue : 0.0;
}

#pragma mark - Unified Pro Video & Audio Host View (Frosted HUD, Preview Scrubber, Gestures, Media Keys, Inline Trim)

// Shared helper to execute lossless trim (supports MP4/MOV/M4V directly and MKV/TS/FLV via lossless remux).
static void ExecuteLosslessTrim(LPHost *target, NSString *path, double startSec, double endSec) {
    if (!LPCanReadDiskFile(path) || !LPIsVideoPath(path) || endSec <= startSec + 0.1) return;
    NSURL *src = [NSURL fileURLWithPath:path];
    NSURL *dir = src.URLByDeletingLastPathComponent;
    NSString *ext = path.pathExtension.lowercaseString;
    BOOL demuxed = LPIsDemuxedPath(path);
    AVFileType ft = (!demuxed && [ext isEqualToString:LPS("mov")]) ? AVFileTypeQuickTimeMovie : AVFileTypeMPEG4;
    NSString *outExt = (!demuxed && [ext isEqualToString:LPS("mov")]) ? LPS("mov") : LPS("mp4");
    NSString *base = [path.lastPathComponent.stringByDeletingPathExtension stringByAppendingString:LPS("-trimmed")];
    NSURL *dst = [dir URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", base, outExt]];
    for (int n = 2; n < 1000 && [NSFileManager.defaultManager fileExistsAtPath:dst.path]; n++)
        dst = [dir URLByAppendingPathComponent:[NSString stringWithFormat:@"%@ %d.%@", base, n, outExt]];

    LPToastCOnHost(target, "Trimming video losslessly…");
    LPSetDockProgress(0.2);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSURL *inputURL = src;
        NSURL *tempRemux = nil;
        if (demuxed) {
            tempRemux = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"redroom-trim-%@.mp4", NSUUID.UUID.UUIDString]]];
            if (!LPRemuxFileToMP4Sync(path, tempRemux)) {
                [NSFileManager.defaultManager removeItemAtURL:tempRemux error:nil];
                LPSetDockProgress(-1.0);
                LPToastCOnHostMain(target, "Couldn’t remux codec for lossless trim");
                return;
            }
            LPSetDockProgress(0.55);
            inputURL = tempRemux;
        }
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:inputURL options:nil];
        AVAssetExportSession *exp = [AVAssetExportSession exportSessionWithAsset:asset presetName:AVAssetExportPresetPassthrough];
        if (!exp) {
            if (tempRemux) [NSFileManager.defaultManager removeItemAtURL:tempRemux error:nil];
            LPSetDockProgress(-1.0);
            LPToastCOnHostMain(target, "Couldn’t trim video");
            return;
        }
        exp.outputURL = dst;
        exp.outputFileType = ft;
        exp.shouldOptimizeForNetworkUse = YES;
        exp.timeRange = CMTimeRangeFromTimeToTime(CMTimeMakeWithSeconds(startSec, 600), CMTimeMakeWithSeconds(endSec, 600));
        [exp exportAsynchronouslyWithCompletionHandler:^{
            if (tempRemux) [NSFileManager.defaultManager removeItemAtURL:tempRemux error:nil];
            LPSetDockProgress(-1.0);
            BOOL ok = (exp.status == AVAssetExportSessionStatusCompleted);
            if (ok) {
                LPShowExportResultChip(target, dst, [LPS("Saved ") stringByAppendingString:dst.lastPathComponent]);
                dispatch_async(dispatch_get_main_queue(), ^{ [target dispatch:LPS("changed") value:@"" number:0]; });
            } else {
                LPToastAndChangeOnHostMain(target, LPS("Couldn’t trim video"), NO);
            }
        }];
    });
}

// Background keyframe hover-preview thumbnail generator for Blood-demuxed containers (MKV/WebM/TS/AVI/FLV).
LP_DIRECT_MEMBERS
@interface LPMkvPreviewGen : NSObject
- (instancetype)initWithPath:(NSString *)path;
- (void)requestThumbnailAtSeconds:(double)sec completion:(void (^)(NSImage *img))completion;
- (void)invalidate;
- (void)cleanupSync;
- (BOOL)ensureOpenSync;
@end

@implementation LPMkvPreviewGen {
    NSString *_path;
    int _fd;
    const uint8_t *_bytes;
    size_t _fileLen;
    uint64_t _demux;
    uint64_t _vTrackNum;
    CMVideoFormatDescriptionRef _vFmt;
    VTDecompressionSessionRef _sess;
    uint8_t *_scratch;
    size_t _scratchCap;
    LPDemuxThread *_thread;
    _Atomic uint64_t _latestReq;
    _Atomic BOOL _dead;
    BOOL _ready;
    LPThumbCtx _ctx;
}

- (instancetype)initWithPath:(NSString *)path {
    if ((self = [super init])) {
        _path = path;
        _fd = -1;
        _scratchCap = 2 * 1024 * 1024;
        _thread = [LPDemuxThread new];
    }
    return self;
}

- (void)dealloc {
    LPRunSync(_thread, ^{ [self cleanupSync]; });
    [_thread stop];
}

- (void)cleanupSync {
    if (_sess) { VTDecompressionSessionInvalidate(_sess); CFRelease(_sess); _sess = NULL; }
    if (_vFmt) { CFRelease(_vFmt); _vFmt = NULL; }
    if (_demux) { redroom_media_drop(_demux); _demux = 0; }
    if (_bytes) { munmap((void *)_bytes, _fileLen); _bytes = NULL; _fileLen = 0; }
    if (_fd >= 0) { close(_fd); _fd = -1; }
    if (_scratch) { free(_scratch); _scratch = NULL; }
    _ready = NO;
}

- (BOOL)ensureOpenSync {
    if (_ready) return YES;
    if (atomic_load(&_dead)) return NO;
    if (!MMapFile(_path, &_fd, &_bytes, &_fileLen)) return NO;
    _demux = redroom_media_open(_bytes, _fileLen);
    if (!_demux) { [self cleanupSync]; return NO; }
    _scratch = malloc(_scratchCap);
    NSArray<LPMediaTrackInfo *> *tracks = ReadMediaInfo(_demux, _bytes, _fileLen, NULL, NULL);
    LPMediaTrackInfo *vt = nil;
    for (LPMediaTrackInfo *t in tracks) if (t.kind == 1 && (!vt || t.isDefault)) vt = t;
    if (!vt || [vt.codecID isEqualToString:LPS("V_MJPEG")]) { [self cleanupSync]; return NO; }
    _vTrackNum = vt.number;
    const uint8_t *firstFrame = NULL; size_t firstLen = 0; NSData *vp9Copy = nil;
    if ([vt.codecID isEqualToString:LPS("V_VP9")] && !vt.codecPrivate.length) {
        LPMkvPacket peek;
        while (redroom_media_next(_demux, _bytes, _fileLen, &peek, _scratch, _scratchCap)) {
            const uint8_t *p = PacketPtr(&peek, _bytes, _fileLen, _scratch, _scratchCap);
            if (peek.track_num == vt.number && peek.length && p) {
                vp9Copy = [NSData dataWithBytes:p length:MIN((size_t)16, (size_t)peek.length)];
                firstFrame = vp9Copy.bytes; firstLen = vp9Copy.length;
                break;
            }
        }
        redroom_media_seek(_demux, _bytes, _fileLen, 0);
    }
    _vFmt = CreateVideoFormat(vt, firstFrame, firstLen);
    if (!_vFmt) { [self cleanupSync]; return NO; }
    VTDecompressionOutputCallbackRecord cb = { ThumbDecodeCallback, &_ctx };
    if (VTDecompressionSessionCreate(kCFAllocatorDefault, _vFmt, NULL, NULL, &cb, &_sess) != noErr || !_sess) {
        [self cleanupSync];
        return NO;
    }
    _ready = YES;
    return YES;
}

- (void)requestThumbnailAtSeconds:(double)sec completion:(void (^)(NSImage *img))completion {
    if (atomic_load(&_dead)) return;
    uint64_t req = atomic_fetch_add(&_latestReq, 1) + 1;
    LPRunAsync(_thread, ^{
        if (atomic_load(&self->_dead) || atomic_load(&self->_latestReq) != req) return;
        if (![self ensureOpenSync]) return;
        if (atomic_load(&self->_latestReq) != req) return;
        redroom_media_seek(self->_demux, self->_bytes, self->_fileLen, (int64_t)(MAX(0, sec) * 1e9));
        self->_ctx.image = NULL;
        LPMkvPacket pkt;
        int tries = 0;
        while (tries < 60 && !self->_ctx.image &&
               atomic_load(&self->_latestReq) == req &&
               redroom_media_next(self->_demux, self->_bytes, self->_fileLen, &pkt, self->_scratch, self->_scratchCap)) {
            const uint8_t *p = PacketPtr(&pkt, self->_bytes, self->_fileLen, self->_scratch, self->_scratchCap);
            if (pkt.track_num != self->_vTrackNum || !pkt.length || !p) continue;
            if (tries == 0 && !(pkt.flags & 1)) continue;
            tries++;
            CMBlockBufferRef bb = NULL;
            if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, (size_t)pkt.length,
                    kCFAllocatorDefault, NULL, 0, (size_t)pkt.length, 0, &bb) == noErr && bb) {
                CMBlockBufferReplaceDataBytes(p, bb, 0, (size_t)pkt.length);
                CMSampleTimingInfo ti = {
                    .duration = kCMTimeInvalid,
                    .presentationTimeStamp = CMTimeMake(pkt.pts_ns, 1000000000),
                    .decodeTimeStamp = kCMTimeInvalid,
                };
                size_t sz = (size_t)pkt.length;
                CMSampleBufferRef sb = NULL;
                if (CMSampleBufferCreateReady(kCFAllocatorDefault, bb, self->_vFmt, 1, 1, &ti, 1, &sz, &sb) == noErr && sb) {
                    VTDecompressionSessionDecodeFrame(self->_sess, sb, 0, NULL, NULL);
                    VTDecompressionSessionWaitForAsynchronousFrames(self->_sess);
                    CFRelease(sb);
                }
                CFRelease(bb);
            }
        }
        CGImageRef cg = self->_ctx.image;
        self->_ctx.image = NULL;
        if (cg) {
            NSImage *img = [[NSImage alloc] initWithCGImage:cg size:NSMakeSize(CGImageGetWidth(cg), CGImageGetHeight(cg))];
            CGImageRelease(cg);
            if (atomic_load(&self->_latestReq) == req) {
                dispatch_async(dispatch_get_main_queue(), ^{ completion(img); });
            }
        }
    });
}

- (void)invalidate {
    atomic_store(&_dead, YES);
    atomic_fetch_add(&_latestReq, 1);
    LPRunAsync(_thread, ^{ [self cleanupSync]; });
}
@end

// Spacious HUD icon button with subtle hover pill, tactile 0.96 press scale, and no focus stealing.
@interface LPHudButton : NSButton
@end
@implementation LPHudButton {
    BOOL _hovered;
}
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.bordered = NO;
        self.wantsLayer = YES;
        self.layer.cornerRadius = 8;
        self.refusesFirstResponder = YES;
        [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
            options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
              owner:self userInfo:nil]];
    }
    return self;
}
- (void)mouseEntered:(NSEvent *)event {
    _hovered = YES;
    self.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:0.13].CGColor;
}
- (void)mouseExited:(NSEvent *)event {
    _hovered = NO;
    self.layer.backgroundColor = NSColor.clearColor.CGColor;
}
- (void)mouseDown:(NSEvent *)event {
    NSRect b = self.bounds;
    CATransform3D t = CATransform3DMakeTranslation(NSMidX(b), NSMidY(b), 0);
    t = CATransform3DScale(t, 0.96, 0.96, 1.0);
    t = CATransform3DTranslate(t, -NSMidX(b), -NSMidY(b), 0);
    self.layer.transform = t;
    [super mouseDown:event];
    self.layer.transform = CATransform3DIdentity;
}
@end

// Computes 120 normalized RMS amplitude bars asynchronously (supports AVAsset & Blood-demuxed audio).
static void ComputeAudioWaveformAsync(NSString *path, BOOL isDemuxed, void (^completion)(NSData *peaks)) {
    if (!path.length || LPIsStreamURL(path) || !completion) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            enum { kBins = 120 };
            double sumSq[kBins] = {0};
            uint64_t counts[kBins] = {0};
            BOOL ok = NO;

            if (!isDemuxed) {
                AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
                AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
                double dur = CMTimeGetSeconds(asset.duration);
                if (track && isfinite(dur) && dur > 0.1) {
                    AVAssetReader *reader = [[AVAssetReader alloc] initWithAsset:asset error:nil];
                    NSDictionary *opts = @{
                        AVFormatIDKey: @(kAudioFormatLinearPCM),
                        AVSampleRateKey: @8000,
                        AVNumberOfChannelsKey: @1,
                        AVLinearPCMBitDepthKey: @32,
                        AVLinearPCMIsFloatKey: @YES,
                        AVLinearPCMIsBigEndianKey: @NO,
                        AVLinearPCMIsNonInterleaved: @NO,
                    };
                    AVAssetReaderTrackOutput *out = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:opts];
                    out.alwaysCopiesSampleData = NO;
                    if (reader && [reader canAddOutput:out]) {
                        [reader addOutput:out];
                        if ([reader startReading]) {
                            double totalExpected = MAX(1.0, dur * 8000.0);
                            uint64_t sampleIdx = 0;
                            for (;;) {
                                CMSampleBufferRef sb = [out copyNextSampleBuffer];
                                if (!sb) break;
                                CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
                                if (bb) {
                                    size_t len = 0; char *ptr = NULL;
                                    if (CMBlockBufferGetDataPointer(bb, 0, NULL, &len, &ptr) == noErr && ptr && len >= 4) {
                                        const float *f = (const float *)ptr;
                                        size_t n = len / sizeof(float);
                                        for (size_t i = 0; i < n; i++) {
                                            int bin = (int)((double)(sampleIdx++) * (double)kBins / totalExpected);
                                            if (bin < 0) bin = 0;
                                            if (bin >= kBins) bin = kBins - 1;
                                            double v = f[i];
                                            sumSq[bin] += v * v;
                                            counts[bin]++;
                                        }
                                    }
                                }
                                CFRelease(sb);
                            }
                            ok = (sampleIdx > 64);
                        }
                    }
                }
            } else {
                // Blood-demuxed audio (Ogg/Opus/Vorbis/MKV): decode locally on this single thread.
                int fd = -1; const uint8_t *bytes = NULL; size_t flen = 0;
                if (MMapFile(path, &fd, &bytes, &flen)) {
                    uint64_t h = redroom_media_open(bytes, flen);
                    if (h) {
                        int64_t durNs = 0;
                        NSArray<LPMediaTrackInfo *> *tracks = ReadMediaInfo(h, bytes, flen, &durNs, NULL);
                        LPMediaTrackInfo *aTrack = nil;
                        for (LPMediaTrackInfo *t in tracks) if (t.kind == 2 && (!aTrack || t.isDefault)) aTrack = t;
                        CMAudioFormatDescriptionRef fmt = aTrack ? CreateAudioFormat(aTrack) : NULL;
                        const AudioStreamBasicDescription *srcAsbd = fmt ? CMAudioFormatDescriptionGetStreamBasicDescription(fmt) : NULL;
                        if (srcAsbd && durNs > 0) {
                            AudioStreamBasicDescription pcm = {0};
                            pcm.mSampleRate = 8000.0;
                            pcm.mFormatID = kAudioFormatLinearPCM;
                            pcm.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
                            pcm.mChannelsPerFrame = 1;
                            pcm.mBitsPerChannel = 32;
                            pcm.mBytesPerFrame = 4;
                            pcm.mFramesPerPacket = 1;
                            pcm.mBytesPerPacket = 4;
                            AudioConverterRef conv = NULL;
                            if (AudioConverterNew(srcAsbd, &pcm, &conv) == noErr && conv) {
                                size_t mlen = 0;
                                const void *magic = CMAudioFormatDescriptionGetMagicCookie(fmt, &mlen);
                                if (magic && mlen > 0)
                                    AudioConverterSetProperty(conv, kAudioConverterDecompressionMagicCookie, (UInt32)mlen, magic);
                                size_t scCap = 256 * 1024;
                                uint8_t *sc = malloc(scCap);
                                size_t pCap = 1024, pCnt = 0;
                                LPHlsRawPkt *pkts = malloc(pCap * sizeof(LPHlsRawPkt));
                                NSMutableArray<NSData *> *owned = [NSMutableArray array];
                                LPMkvPacket mp;
                                while (redroom_media_next(h, bytes, flen, &mp, sc, scCap)) {
                                    if (mp.track_num != aTrack.number || !mp.length) continue;
                                    const uint8_t *p = PacketPtr(&mp, bytes, flen, sc, scCap);
                                    if (!p) continue;
                                    if (mp.offset == 0 && p == sc) {
                                        NSData *cp = [NSData dataWithBytes:p length:(size_t)mp.length];
                                        [owned addObject:cp];
                                        p = cp.bytes;
                                    }
                                    if (pCnt >= pCap) { pCap *= 2; pkts = realloc(pkts, pCap * sizeof(LPHlsRawPkt)); }
                                    pkts[pCnt++] = (LPHlsRawPkt){ p, (size_t)mp.length, mp.pts_ns, mp.duration_ns, YES };
                                }
                                if (pCnt > 0) {
                                    LPAudioDecFeed df = { pkts, pCnt, 0, {0} };
                                    float chunk[2048];
                                    double totalExpected = MAX(1.0, ((double)durNs / 1e9) * 8000.0);
                                    uint64_t sampleIdx = 0;
                                    for (;;) {
                                        UInt32 outFrames = 2048;
                                        AudioBufferList abl = { .mNumberBuffers = 1, .mBuffers = {{ .mNumberChannels = 1, .mDataByteSize = sizeof(chunk), .mData = chunk }} };
                                        OSStatus st = AudioConverterFillComplexBuffer(conv, AudioDecInputProc, &df, &outFrames, &abl, NULL);
                                        for (UInt32 i = 0; i < outFrames; i++) {
                                            int bin = (int)((double)(sampleIdx++) * (double)kBins / totalExpected);
                                            if (bin < 0) bin = 0;
                                            if (bin >= kBins) bin = kBins - 1;
                                            double v = chunk[i];
                                            sumSq[bin] += v * v;
                                            counts[bin]++;
                                        }
                                        if (st != noErr || outFrames == 0) break;
                                    }
                                    ok = (sampleIdx > 64);
                                }
                                free(pkts);
                                free(sc);
                                AudioConverterDispose(conv);
                            }
                        }
                        if (fmt) CFRelease(fmt);
                        redroom_media_drop(h);
                    }
                    munmap((void *)bytes, flen);
                    close(fd);
                }
            }

            if (!ok) return;
            float peaks[kBins];
            float sorted[kBins];
            for (int i = 0; i < kBins; i++) {
                float rms = counts[i] ? (float)sqrt(sumSq[i] / (double)counts[i]) : 0.0f;
                peaks[i] = rms;
                sorted[i] = rms;
            }
            for (int i = 0; i < kBins - 1; i++) {
                for (int j = i + 1; j < kBins; j++) {
                    if (sorted[j] < sorted[i]) { float t = sorted[i]; sorted[i] = sorted[j]; sorted[j] = t; }
                }
            }
            float norm = MAX(0.01f, sorted[(int)(kBins * 0.96)]);
            for (int i = 0; i < kBins; i++) {
                float v = powf(MIN(1.0f, peaks[i] / norm), 0.72f);
                peaks[i] = MAX(0.08f, MIN(1.0f, v));
            }
            NSData *data = [NSData dataWithBytes:peaks length:sizeof(peaks)];
            dispatch_async(dispatch_get_main_queue(), ^{ completion(data); });
        }
    });
}

static NSString *FormatAudioAssetMeta(NSString *path, AVAsset *asset) {
    NSString *ext = path.pathExtension.uppercaseString;
    if (!asset) return ext;
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    CMAudioFormatDescriptionRef fmt = track.formatDescriptions.count
        ? (__bridge CMAudioFormatDescriptionRef)track.formatDescriptions.firstObject : NULL;
    const AudioStreamBasicDescription *asbd = fmt ? CMAudioFormatDescriptionGetStreamBasicDescription(fmt) : NULL;
    if (!asbd) return ext;

    NSString *codec = ext;
    BOOL lossless = NO;
    UInt32 bits = asbd->mBitsPerChannel;
    if (asbd->mFormatID == kAudioFormatFLAC) { codec = LPS("FLAC"); lossless = YES; }
    else if (asbd->mFormatID == kAudioFormatAppleLossless) { codec = LPS("ALAC"); lossless = YES; }
    else if (asbd->mFormatID == kAudioFormatLinearPCM) { codec = ext.length ? ext : LPS("PCM"); lossless = YES; }
    else if (asbd->mFormatID == kAudioFormatMPEG4AAC) { codec = LPS("AAC"); }
    else if (asbd->mFormatID == kAudioFormatMPEGLayer3) { codec = LPS("MP3"); }
    if (lossless && !bits) {
        if (asbd->mFormatFlags == kAppleLosslessFormatFlag_16BitSourceData) bits = 16;
        else if (asbd->mFormatFlags == kAppleLosslessFormatFlag_20BitSourceData) bits = 20;
        else if (asbd->mFormatFlags == kAppleLosslessFormatFlag_24BitSourceData) bits = 24;
        else if (asbd->mFormatFlags == kAppleLosslessFormatFlag_32BitSourceData) bits = 32;
    }
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (codec.length) [parts addObject:codec];
    if (bits >= 8) [parts addObject:LPFmt("%u-bit", bits)];
    if (asbd->mSampleRate > 0) [parts addObject:LPFmt("%.1f kHz", asbd->mSampleRate / 1000.0)];
    if (asbd->mChannelsPerFrame > 0) [parts addObject:LPFmt("%uch", asbd->mChannelsPerFrame)];
    if (lossless) [parts addObject:LPS("Lossless")];
    return [parts componentsJoinedByString:LPS("  ·  ")];
}

// Custom full-width video timeline scrubber with crimson progress, A-B range highlight,
// chapter ticks, audio waveform mode, instant click-anywhere seek, hover preview callbacks, and inline Trim handles.
typedef NS_ENUM(NSInteger, LPScrubDragKind) {
    LPScrubDragNone = 0,
    LPScrubDragPlayhead,
    LPScrubDragTrimStart,
    LPScrubDragTrimEnd,
};

LP_DIRECT_MEMBERS
@interface LPScrubberView : NSView
@property (nonatomic) double duration;
@property (nonatomic) double currentTime;
@property (nonatomic) double abStart;
@property (nonatomic) double abEnd;
@property (nonatomic) NSArray<LPChapter *> *chapters;
@property (nonatomic) NSData *waveform;
@property (nonatomic) BOOL trimMode;
@property (nonatomic) double trimStart;
@property (nonatomic) double trimEnd;
@property (nonatomic, readonly) BOOL dragging;
@property (nonatomic, copy) void (^onSeek)(double seconds, BOOL dragging);
@property (nonatomic, copy) void (^onHover)(double seconds, CGFloat xInView, BOOL visible);
@property (nonatomic, copy) void (^onTrimChange)(double startSec, double endSec, double previewSec);
- (CGFloat)trackInset;
- (CGFloat)xForTime:(double)t;
- (double)timeForX:(CGFloat)x;
- (void)applyDragAtX:(CGFloat)x dragging:(BOOL)dragging;
@end

@implementation LPScrubberView {
    BOOL _hovering;
    CGFloat _hoverX;
    LPScrubDragKind _dragKind;
    NSInteger _lastHapticChapter;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _abStart = -1.0; _abEnd = -1.0;
        _lastHapticChapter = -1;
        [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
            options:NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved |
                    NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
              owner:self userInfo:nil]];
    }
    return self;
}

- (BOOL)dragging { return _dragKind != LPScrubDragNone; }

- (CGFloat)trackInset { return 8.0; }

- (CGFloat)xForTime:(double)t {
    CGFloat ins = [self trackInset];
    CGFloat w = MAX(1.0, self.bounds.size.width - ins * 2.0);
    double frac = (_duration > 0) ? MAX(0.0, MIN(1.0, t / _duration)) : 0.0;
    return ins + frac * w;
}

- (double)timeForX:(CGFloat)x {
    CGFloat ins = [self trackInset];
    CGFloat w = MAX(1.0, self.bounds.size.width - ins * 2.0);
    double frac = MAX(0.0, MIN(1.0, (x - ins) / w));
    return (_duration > 0) ? frac * _duration : 0.0;
}

- (void)drawRect:(NSRect)dirtyRect {
    NSRect b = self.bounds;
    CGFloat ins = [self trackInset];
    CGFloat tw = MAX(1.0, b.size.width - ins * 2.0);

    // Real audio RMS waveform mode
    if (_waveform.length >= 16 && !_trimMode && _duration > 0) {
        NSUInteger n = _waveform.length / sizeof(float);
        const float *peaks = (const float *)_waveform.bytes;
        CGFloat px = [self xForTime:_currentTime];
        CGFloat hx = _hovering ? MAX(ins, MIN(ins + tw, _hoverX)) : -1.0;
        CGFloat step = tw / (CGFloat)n;
        CGFloat bw = MAX(1.5, step - 1.2);
        CGFloat maxH = MAX(6.0, b.size.height - 4.0);
        CGFloat midY = NSMidY(b);
        NSColor *playedCol = [NSColor colorWithRed:1.0 green:0.28 blue:0.36 alpha:0.96];
        NSColor *hoverCol  = [NSColor colorWithWhite:1 alpha:0.48];
        NSColor *idleCol   = [NSColor colorWithWhite:1 alpha:0.24];
        for (NSUInteger i = 0; i < n; i++) {
            CGFloat bx = ins + (CGFloat)i * step;
            CGFloat bh = MAX(3.0, (CGFloat)peaks[i] * maxH);
            NSRect r = NSMakeRect(bx, midY - bh * 0.5, bw, bh);
            if (bx + bw * 0.5 <= px) [playedCol setFill];
            else if (_hovering && bx <= hx) [hoverCol setFill];
            else [idleCol setFill];
            [[NSBezierPath bezierPathWithRoundedRect:r xRadius:bw * 0.5 yRadius:bw * 0.5] fill];
        }
        [NSColor.whiteColor setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(px - 1.0, 2.0, 2.0, b.size.height - 4.0) xRadius:1.0 yRadius:1.0] fill];
        return;
    }

    CGFloat th = (_hovering || _dragKind != LPScrubDragNone || _trimMode) ? 6.5 : 4.0;
    CGFloat ty = floor((b.size.height - th) / 2.0);
    NSRect trackRect = NSMakeRect(ins, ty, tw, th);

    // Base track
    [[NSColor colorWithWhite:1 alpha:0.22] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:trackRect xRadius:th / 2 yRadius:th / 2] fill];

    if (_duration > 0) {
        // Hover ghost preview fill
        if (_hovering && !_trimMode) {
            CGFloat hx = MAX(ins, MIN(ins + tw, _hoverX));
            [[NSColor colorWithWhite:1 alpha:0.16] setFill];
            [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(ins, ty, hx - ins, th) xRadius:th / 2 yRadius:th / 2] fill];
        }

        // Played crimson progress fill
        CGFloat px = [self xForTime:_currentTime];
        [[NSColor colorWithRed:1.0 green:0.26 blue:0.34 alpha:0.96] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(ins, ty, MAX(0, px - ins), th) xRadius:th / 2 yRadius:th / 2] fill];

        // A-B loop range highlight
        if (_abStart >= 0 && !_trimMode) {
            CGFloat ax = [self xForTime:_abStart];
            if (_abEnd > _abStart) {
                CGFloat bx = [self xForTime:_abEnd];
                [[NSColor colorWithRed:1.0 green:0.74 blue:0.18 alpha:0.82] setFill];
                [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(ax, ty, MAX(2, bx - ax), th) xRadius:th / 2 yRadius:th / 2] fill];
            } else {
                [[NSColor colorWithRed:1.0 green:0.74 blue:0.18 alpha:0.95] setFill];
                NSRectFill(NSMakeRect(ax - 1, ty - 3, 2, th + 6));
            }
        }

        // Chapter ticks
        if (_chapters.count && !_trimMode) {
            [[NSColor colorWithWhite:0 alpha:0.65] setFill];
            for (LPChapter *c in _chapters) {
                if (c.startSec <= 0.1 || c.startSec >= _duration - 0.1) continue;
                CGFloat cx = floor([self xForTime:c.startSec]);
                NSRectFill(NSMakeRect(cx, ty, 2.0, th));
            }
        }

        // Inline Trim overlay (QuickTime-style golden range + chunky draggable handles)
        if (_trimMode) {
            CGFloat lx = [self xForTime:_trimStart];
            CGFloat rx = [self xForTime:_trimEnd];
            [[NSColor colorWithWhite:0 alpha:0.55] setFill];
            NSRectFill(NSMakeRect(ins, ty - 3, MAX(0, lx - ins), th + 6));
            NSRectFill(NSMakeRect(rx, ty - 3, MAX(0, ins + tw - rx), th + 6));

            NSColor *gold = [NSColor colorWithRed:0.98 green:0.76 blue:0.18 alpha:1.0];
            [gold setFill];
            NSRectFill(NSMakeRect(lx, ty + th + 1, MAX(2, rx - lx), 2.0));
            NSRectFill(NSMakeRect(lx, ty - 3, MAX(2, rx - lx), 2.0));

            NSRect lHandle = NSMakeRect(lx - 5, floor((b.size.height - 20) / 2), 10, 20);
            NSRect rHandle = NSMakeRect(rx - 5, floor((b.size.height - 20) / 2), 10, 20);
            [[NSBezierPath bezierPathWithRoundedRect:lHandle xRadius:3.5 yRadius:3.5] fill];
            [[NSBezierPath bezierPathWithRoundedRect:rHandle xRadius:3.5 yRadius:3.5] fill];
            [[NSColor colorWithWhite:0 alpha:0.55] setFill];
            NSRectFill(NSMakeRect(NSMidX(lHandle) - 0.75, lHandle.origin.y + 5, 1.5, 10));
            NSRectFill(NSMakeRect(NSMidX(rHandle) - 0.75, rHandle.origin.y + 5, 1.5, 10));
        }

        // Playhead knob
        CGFloat ks = (_hovering || _dragKind == LPScrubDragPlayhead) ? 12.0 : 8.0;
        NSRect knob = NSMakeRect(px - ks / 2, floor((b.size.height - ks) / 2), ks, ks);
        [NSColor.whiteColor setFill];
        [[NSBezierPath bezierPathWithOvalInRect:knob] fill];
    }
}

- (void)mouseEntered:(NSEvent *)event {
    _hovering = YES;
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    _hoverX = pt.x;
    self.needsDisplay = YES;
    if (_onHover && _duration > 0) _onHover([self timeForX:pt.x], pt.x, YES);
}

- (void)mouseMoved:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    _hoverX = pt.x;
    self.needsDisplay = YES;
    if (_onHover && _duration > 0) _onHover([self timeForX:pt.x], pt.x, YES);
}

- (void)mouseExited:(NSEvent *)event {
    _hovering = NO;
    self.needsDisplay = YES;
    if (_onHover && _dragKind == LPScrubDragNone) _onHover(0, 0, NO);
}

- (void)mouseDown:(NSEvent *)event {
    if (_duration <= 0) return;
    _lastHapticChapter = -1;
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    if (_trimMode) {
        CGFloat lx = [self xForTime:_trimStart];
        CGFloat rx = [self xForTime:_trimEnd];
        if (fabs(pt.x - lx) <= 12) _dragKind = LPScrubDragTrimStart;
        else if (fabs(pt.x - rx) <= 12) _dragKind = LPScrubDragTrimEnd;
        else _dragKind = LPScrubDragPlayhead;
    } else {
        _dragKind = LPScrubDragPlayhead;
    }
    [self applyDragAtX:pt.x dragging:YES];
}

- (void)mouseDragged:(NSEvent *)event {
    if (_dragKind == LPScrubDragNone) return;
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    [self applyDragAtX:pt.x dragging:YES];
}

- (void)mouseUp:(NSEvent *)event {
    if (_dragKind == LPScrubDragNone) return;
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    LPScrubDragKind kind = _dragKind;
    _dragKind = LPScrubDragNone;
    _lastHapticChapter = -1;
    if (kind == LPScrubDragPlayhead && _onSeek) _onSeek([self timeForX:pt.x], NO);
    if (!_hovering && _onHover) _onHover(0, 0, NO);
    self.needsDisplay = YES;
}

- (void)applyDragAtX:(CGFloat)x dragging:(BOOL)dragging {
    _hoverX = x;
    double t = [self timeForX:x];
    if (_dragKind == LPScrubDragTrimStart) {
        _trimStart = MAX(0.0, MIN(_trimEnd - 0.25, t));
        _currentTime = _trimStart;
        if (_onTrimChange) _onTrimChange(_trimStart, _trimEnd, _trimStart);
    } else if (_dragKind == LPScrubDragTrimEnd) {
        _trimEnd = MIN(_duration, MAX(_trimStart + 0.25, t));
        _currentTime = _trimEnd;
        if (_onTrimChange) _onTrimChange(_trimStart, _trimEnd, _trimEnd);
    } else {
        if (dragging && _chapters.count && _duration > 0) {
            NSInteger hit = -1;
            for (NSUInteger i = 0; i < _chapters.count; i++) {
                double cs = _chapters[i].startSec;
                if (cs <= 0.1 || cs >= _duration - 0.1) continue;
                if (fabs(x - [self xForTime:cs]) <= 4.0) { hit = (NSInteger)i; break; }
            }
            if (hit >= 0 && hit != _lastHapticChapter) LPHaptic(NSHapticFeedbackPatternAlignment);
            _lastHapticChapter = hit;
        }
        _currentTime = t;
        if (_onSeek) _onSeek(t, dragging);
    }
    if (_onHover && _duration > 0) _onHover(t, x, YES);
    self.needsDisplay = YES;
}
@end

// Custom 0%-200% volume bar with crimson boost segment above 100% and magnetic haptic snap at 100%.
LP_DIRECT_MEMBERS
@interface LPVolumeBar : NSView
@property (nonatomic) float value; // 0.0 .. 2.0
@property (nonatomic, copy) void (^onChange)(float val);
- (void)applyX:(CGFloat)x;
@end

@implementation LPVolumeBar {
    BOOL _hovering;
    BOOL _dragging;
    BOOL _snapped100;
}
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _value = 1.0f;
        [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
            options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
              owner:self userInfo:nil]];
    }
    return self;
}
- (void)drawRect:(NSRect)dirtyRect {
    NSRect b = self.bounds;
    CGFloat ins = 6.0, tw = MAX(1.0, b.size.width - ins * 2.0), th = (_hovering || _dragging) ? 5.0 : 3.5;
    CGFloat ty = floor((b.size.height - th) / 2.0);
    [[NSColor colorWithWhite:1 alpha:0.22] setFill];
    [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(ins, ty, tw, th) xRadius:th / 2 yRadius:th / 2] fill];

    CGFloat midX = ins + tw * 0.5;
    CGFloat vx = ins + tw * MAX(0.0f, MIN(1.0f, _value / 2.0f));
    // 0-100% crisp white fill
    CGFloat baseEnd = MIN(vx, midX);
    if (baseEnd > ins) {
        [NSColor.whiteColor setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(ins, ty, baseEnd - ins, th) xRadius:th / 2 yRadius:th / 2] fill];
    }
    // 100-200% crimson boost fill
    if (vx > midX) {
        [[NSColor colorWithRed:1.0 green:0.28 blue:0.35 alpha:0.98] setFill];
        [[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(midX, ty, vx - midX, th) xRadius:th / 2 yRadius:th / 2] fill];
    }
    // 100% notch
    [[NSColor colorWithWhite:1 alpha:0.55] setFill];
    NSRectFill(NSMakeRect(floor(midX), ty - 2, 1.0, th + 4));

    CGFloat ks = (_hovering || _dragging) ? 10.0 : 7.0;
    [NSColor.whiteColor setFill];
    [[NSBezierPath bezierPathWithOvalInRect:NSMakeRect(vx - ks / 2, floor((b.size.height - ks) / 2), ks, ks)] fill];
}
- (void)applyX:(CGFloat)x {
    CGFloat ins = 6.0, tw = MAX(1.0, self.bounds.size.width - ins * 2.0);
    float v = (float)(MAX(0.0, MIN(1.0, (x - ins) / tw)) * 2.0);
    if (fabsf(v - 1.0f) < 0.045f) {
        v = 1.0f; // clean snap back to 100%
        if (!_snapped100) {
            _snapped100 = YES;
            LPHaptic(NSHapticFeedbackPatternAlignment);
        }
    } else {
        _snapped100 = NO;
    }
    _value = v;
    self.needsDisplay = YES;
    if (_onChange) _onChange(v);
}
- (void)mouseEntered:(NSEvent *)e { _hovering = YES; self.needsDisplay = YES; }
- (void)mouseExited:(NSEvent *)e  { _hovering = NO;  self.needsDisplay = YES; }
- (void)mouseDown:(NSEvent *)e    { _dragging = YES; _snapped100 = NO; [self applyX:[self convertPoint:e.locationInWindow fromView:nil].x]; }
- (void)mouseDragged:(NSEvent *)e { [self applyX:[self convertPoint:e.locationInWindow fromView:nil].x]; }
- (void)mouseUp:(NSEvent *)e      { _dragging = NO; _snapped100 = NO; self.needsDisplay = YES; }
@end

// Floating hover-preview thumbnail + timestamp + chapter card above the scrubber.
LP_DIRECT_MEMBERS
@interface LPScrubPreviewView : NSView
@property (nonatomic) NSImageView *thumbView;
@property (nonatomic) NSTextField *timeLbl;
@property (nonatomic) NSTextField *chapLbl;
- (void)updateTime:(double)sec chapter:(NSString *)chapter thumbnail:(NSImage *)thumb;
@end

@implementation LPScrubPreviewView
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layer.backgroundColor = [NSColor colorWithWhite:0.08 alpha:0.92].CGColor;
        self.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.18].CGColor;
        self.layer.borderWidth = 1.0;
        self.layer.cornerRadius = 10;
        self.shadow = ({ NSShadow *sh = [NSShadow new]; sh.shadowColor = [NSColor colorWithWhite:0 alpha:0.65]; sh.shadowBlurRadius = 12; sh.shadowOffset = NSMakeSize(0, -4); sh; });

        _thumbView = [NSImageView new];
        _thumbView.wantsLayer = YES;
        _thumbView.layer.cornerRadius = 7;
        _thumbView.layer.masksToBounds = YES;
        _thumbView.imageScaling = NSImageScaleProportionallyUpOrDown;
        [self addSubview:_thumbView];

        _timeLbl = [NSTextField labelWithString:LPS("0:00")];
        _timeLbl.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightSemibold];
        _timeLbl.textColor = NSColor.whiteColor;
        _timeLbl.alignment = NSTextAlignmentCenter;
        [self addSubview:_timeLbl];

        _chapLbl = [NSTextField labelWithString:@""];
        _chapLbl.font = [NSFont systemFontOfSize:10.5 weight:NSFontWeightMedium];
        _chapLbl.textColor = NSColor.secondaryLabelColor;
        _chapLbl.alignment = NSTextAlignmentCenter;
        _chapLbl.lineBreakMode = NSLineBreakByTruncatingTail;
        [self addSubview:_chapLbl];
    }
    return self;
}
- (NSView *)hitTest:(NSPoint)point { return nil; }
- (void)updateTime:(double)sec chapter:(NSString *)chapter thumbnail:(NSImage *)thumb {
    _timeLbl.stringValue = LPFormatDuration(sec);
    _chapLbl.stringValue = chapter ?: @"";
    BOOL hasThumb = (thumb != nil);
    BOOL hasChap = (chapter.length > 0);
    _thumbView.hidden = !hasThumb;
    if (thumb) _thumbView.image = thumb;
    _chapLbl.hidden = !hasChap;
    CGFloat w = hasThumb ? 172.0 : (hasChap ? 148.0 : 64.0);
    CGFloat h = hasThumb ? (hasChap ? 132.0 : 116.0) : (hasChap ? 42.0 : 26.0);
    self.frame = NSMakeRect(self.frame.origin.x, self.frame.origin.y, w, h);
    if (hasThumb) {
        _thumbView.frame = NSMakeRect(5, h - 95, w - 10, 90);
        if (hasChap) {
            _chapLbl.frame = NSMakeRect(6, 20, w - 12, 14);
            _timeLbl.frame = NSMakeRect(6, 4, w - 12, 15);
        } else {
            _timeLbl.frame = NSMakeRect(6, 5, w - 12, 16);
        }
    } else if (hasChap) {
        _chapLbl.frame = NSMakeRect(8, 22, w - 16, 14);
        _timeLbl.frame = NSMakeRect(8, 5, w - 16, 15);
    } else {
        _timeLbl.frame = NSMakeRect(4, 5, w - 8, 16);
    }
}
@end

static double LoadSubDelay(NSString *path) {
    if (!path.length) return 0.0;
    NSDictionary *dict = [NSUserDefaults.standardUserDefaults dictionaryForKey:LPS("videoSubDelays")];
    NSNumber *v = dict[path];
    return v ? v.doubleValue : 0.0;
}

static void SaveSubDelay(NSString *path, double delay) {
    if (!path.length) return;
    NSMutableDictionary *dict = [[NSUserDefaults.standardUserDefaults dictionaryForKey:LPS("videoSubDelays")] mutableCopy]
                                ?: [NSMutableDictionary dictionary];
    if (fabs(delay) < 0.01) [dict removeObjectForKey:path];
    else {
        dict[path] = @(delay);
        if (dict.count > 60) [dict removeObjectForKey:dict.allKeys.firstObject];
    }
    [NSUserDefaults.standardUserDefaults setObject:dict forKey:LPS("videoSubDelays")];
}

static UInt32 CurrentDefaultOutputTransport(void) {
    AudioDeviceID dev = kAudioObjectUnknown;
    UInt32 sz = sizeof(dev);
    AudioObjectPropertyAddress pa = {
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &pa, 0, NULL, &sz, &dev) != noErr || dev == kAudioObjectUnknown)
        return 0;
    UInt32 tr = 0; sz = sizeof(tr);
    AudioObjectPropertyAddress ta = {
        kAudioDevicePropertyTransportType,
        kAudioObjectPropertyScopeGlobal,
        kAudioObjectPropertyElementMain
    };
    AudioObjectGetPropertyData(dev, &ta, 0, NULL, &sz, &tr);
    return tr;
}

static NSData *JPEGDataFromNSImage(NSImage *img) {
    if (!img) return nil;
    CGImageRef cg = [img CGImageForProposedRect:NULL context:nil hints:nil];
    if (!cg) return nil;
    NSMutableData *out = [NSMutableData data];
    CGImageDestinationRef dest = CGImageDestinationCreateWithData((__bridge CFMutableDataRef)out,
        (__bridge CFStringRef)UTTypeJPEG.identifier, 1, NULL);
    if (!dest) return nil;
    CGImageDestinationAddImage(dest, cg, (__bridge CFDictionaryRef)@{(id)kCGImageDestinationLossyCompressionQuality: @0.78});
    BOOL ok = CGImageDestinationFinalize(dest);
    CFRelease(dest);
    return (ok && out.length) ? out : nil;
}

__weak static LPVideoHostView *activeMediaHost;
static void *const LPKVOPlayerCtx = (void *)&LPKVOPlayerCtx;
static void *const LPKVOItemCtx = (void *)&LPKVOItemCtx;

LP_DIRECT_MEMBERS
@interface LPVideoHostView () <AVPictureInPictureControllerDelegate, AVRoutePickerViewDelegate>
+ (void)setupRemoteCommandsOnce;
- (void)setSleepPrevented:(BOOL)prevent;
- (void)applySubtitleFont;
- (void)flashCenterBadge:(NSString *)text persistent:(BOOL)persistent;
- (void)applyLayerTransform;
- (NSString *)chapterTitleAtSeconds:(double)sec;
- (void)handleScrubHoverAtSeconds:(double)sec xInScrubber:(CGFloat)xInScrubber visible:(BOOL)visible;
- (void)syncNowPlayingInfo;
- (void)setupAudioCardForPath:(NSString *)path asset:(AVAsset *)asset;
- (void)attachBoostMixToItem:(AVPlayerItem *)item;
- (void)loadAVChaptersFromAsset:(AVAsset *)asset;
- (void)autoDiscoverSubtitlesForPath:(NSString *)path;
- (void)applyPreferredLanguages;
- (void)captureVideoArtworkForPath:(NSString *)path asset:(AVAsset *)asset;
- (NSInteger)currentVideoFpsMilli;
- (void)handlePlaybackEnded;
- (double)durationSeconds;
- (double)currentSeconds;
- (BOOL)isCurrentlyPlaying;
- (BOOL)isBuffering;
- (BOOL)needsHlsForAirPlay;
- (BOOL)hasActiveAVLegibleTrack;
- (NSString *)activeSubtitleDisplayName;
- (void)attachObserversToPlayer:(AVPlayer *)p item:(AVPlayerItem *)item;
- (void)detachObservers;
- (void)updateAirPlayCard;
- (void)reloadAirPlaySubtitlesIfNeeded;
- (void)swapHlsItemURL:(NSURL *)url seekTo:(double)sec wantPlay:(BOOL)wantPlay openPickerOnReady:(BOOL)openPicker;
- (void)startHlsStreamAndOpenPicker:(BOOL)openPicker;
- (void)autoFetchSubtitleSilent:(BOOL)silent;
- (void)updateUI;
- (void)seekTo:(double)seconds;
- (void)seekTo:(double)seconds tolerant:(BOOL)tolerant;
- (void)seekBy:(double)delta announce:(BOOL)announce;
- (void)applyVolume:(float)vol announce:(BOOL)announce;
- (void)applySpeed:(float)next announce:(BOOL)announce;
- (void)updateTrimLabel;
- (void)showHudTemporarily;
- (void)scheduleHudHideAfter:(NSTimeInterval)delay;
- (void)teardownPlayers;
- (void)openRoutePickerPopover;
- (LPHost *)ownerHost;
- (void)updateZoomToolbarLabel;
- (void)setZoomLevel:(CGFloat)newZoom anchor:(NSPoint)anchor announce:(BOOL)announce;
- (void)showResumePillAtSeconds:(double)sec;
- (void)hideResumePill;
- (void)dismissFrameTextOverlay;
- (void)startChromecastToDevice:(LPCastDevice *)device;
@end

@implementation LPVideoHostView {
    NSString *_path;
    BOOL _isDemuxed;
    BOOL _audioOnly;
    BOOL _photoCasting;
    AVPlayer *_avPlayer;
    AVPlayerLayer *_avLayer;
    AVPlayer *_observedPlayer;
    AVPlayerItem *_observedItem;
    AVAssetImageGenerator *_avPreviewGen;
    LPMkvPreviewGen *_mkvPreviewGen;
    LPBoostCtx *_boostCtx;
    id _avEndObs;
    id _avStallObs;
    id _avFailObs;
    id _routeDetObs;
    id _castDevObs;
    AVRouteDetector *_routeDetector;
    LPMediaEngine *_engine;
    LPHlsServer *_hlsServer;
    LPCastSession *_castSession;
    LPHlsServer *_castServer;
    NSArray<NSDictionary *> *_castTracks;
    double _castKnownDuration;
    BOOL _castPhotoMode;
    BOOL _castPreparing;
    AVPictureInPictureController *_pip;
    NSString *_remuxTempPath;
    BOOL _airplayPreparing;
    uint64_t _airplayGen;
    uint64_t _openGen;

    BOOL _wantsPlay;
    BOOL _pendingOpenRoutePicker;
    BOOL _wasPlayingBeforeRoutePicker;
    double _pendingInitialSeekSec;
    BOOL _pendingInitialPlay;
    CFAbsoluteTime _lastCastSeekAt;
    CFAbsoluteTime _tvStallSince;
    double _tvLastSec;
    int _tvRecoveryAttempts;
    uint64_t _tvReloadCounter;
    uint64_t _savedAudioTrack;
    uint64_t _savedSubTrack;
    NSImage *_videoArtwork;
    NSData *_videoArtworkJPEG;

    NSArray<LPChapter *> *_chapters;
    NSArray<LPSubCue *> *_externalSubs;
    NSString *_externalSubName;
    NSString *_externalSubLang;
    BOOL _externalSubsEnabled;
    double _subDelaySec;
    NSInteger _subSizeIdx; // 0=16pt, 1=20pt, 2=26pt
    NSTimer *_subSyncTimer;

    BOOL _loop;
    BOOL _showRemaining;
    double _abStart, _abEnd; // -1 = unset
    NSInteger _aspectMode;   // 0=Default, 1=Fill, 2=16:9, 3=4:3, 4=2.35:1
    NSInteger _rotQuarter;   // 0..3
    CGFloat _zoom;           // 1.0 .. 8.0
    CGFloat _panX, _panY;    // view points, clamped to zoom bounds
    BOOL _panDragging, _panMoved;
    NSPoint _panStart;
    float _speed;
    float _preHoldSpeed;
    BOOL _holding2x;
    float _volume;           // 0.0 .. 2.0 (200% boost)
    BOOL _muted;
    BOOL _trimMode;
    BOOL _cursorInHud;
    BOOL _cursorInView;
    double _lastPreviewReqSec;
    NSImage *_lastPreviewThumb;
    double _scrollScrubAccum;

    IOPMAssertionID _sleepAssertion;
    NSInteger _sleepAssertionKind; // 0=none, 1=display, 2=system (AirPlay)

    NSView *_videoSurface;
    NSImageView *_ambientBg;
    NSView *_audioCard;
    NSImageView *_artView;
    NSTextField *_audioTitle, *_audioSub, *_audioMeta;
    NSVisualEffectView *_resumePill;
    NSTextField *_resumeLbl;
    NSButton *_resumeStartOverBtn;
    NSTimer *_resumeTimer;
    NSVisualEffectView *_frameTextOverlay;
    NSTextField *_frameTextHdr;
    NSButton *_frameTextCopyBtn;
    NSButton *_frameTextCloseBtn;
    NSScrollView *_frameTextScroll;
    NSTextView *_frameTextView;
    NSView *_airplayCard;
    NSImageView *_airplayIcon;
    NSTextField *_airplayTitle, *_airplayStatus;
    NSButton *_airplayBackBtn, *_airplayRetryBtn;
    NSTextField *_subLabel;
    NSView *_centerBadge;
    NSTextField *_centerBadgeLabel;
    LPScrubPreviewView *_previewCard;

    NSVisualEffectView *_hud;
    NSTextField *_elapsedLabel;
    LPScrubberView *_scrubber;
    NSButton *_remainBtn;

    // Normal playback row controls (clean Apple-native layout)
    LPHudButton *_speedBtn;
    LPHudButton *_tracksBtn;
    LPHudButton *_back10Btn;
    LPHudButton *_playBtn;
    LPHudButton *_fwd10Btn;
    LPHudButton *_muteBtn;
    LPVolumeBar *_volBar;
    AVRoutePickerView *_routePicker;
    LPHudButton *_airplayBtn;
    LPHudButton *_castBtn;
    LPHudButton *_fsBtn;

    // Inline Trim row controls
    NSTextField *_trimInfoLabel;
    NSButton *_trimCancelBtn;
    NSButton *_trimSaveBtn;

    NSTimer *_uiTimer;
    NSTimer *_hideHudTimer;
    NSTimer *_singleClickTimer;
    NSTimer *_hold2xTimer;
    NSTimer *_badgeTimer;
}

+ (void)setupRemoteCommandsOnce {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        MPRemoteCommandCenter *cc = [MPRemoteCommandCenter sharedCommandCenter];
        [cc.playCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
            LPVideoHostView *v = activeMediaHost;
            if (!v || !v.playingVideo) return MPRemoteCommandHandlerStatusNoSuchContent;
            if (![v isCurrentlyPlaying]) [v togglePlay:nil];
            return MPRemoteCommandHandlerStatusSuccess;
        }];
        [cc.pauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
            LPVideoHostView *v = activeMediaHost;
            if (!v || !v.playingVideo) return MPRemoteCommandHandlerStatusNoSuchContent;
            if ([v isCurrentlyPlaying]) [v togglePlay:nil];
            return MPRemoteCommandHandlerStatusSuccess;
        }];
        [cc.togglePlayPauseCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
            LPVideoHostView *v = activeMediaHost;
            if (!v || !v.playingVideo) return MPRemoteCommandHandlerStatusNoSuchContent;
            [v togglePlay:nil];
            return MPRemoteCommandHandlerStatusSuccess;
        }];
        [cc.nextTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
            LPVideoHostView *v = activeMediaHost;
            if (!v || !v.playingVideo) return MPRemoteCommandHandlerStatusNoSuchContent;
            LPEvent(LPS("next"), @"", 0);
            return MPRemoteCommandHandlerStatusSuccess;
        }];
        [cc.previousTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
            LPVideoHostView *v = activeMediaHost;
            if (!v || !v.playingVideo) return MPRemoteCommandHandlerStatusNoSuchContent;
            if (v.isAudioOnly && [v currentSeconds] > 3.0) {
                [v seekTo:0];
                return MPRemoteCommandHandlerStatusSuccess;
            }
            LPEvent(LPS("previous"), @"", 0);
            return MPRemoteCommandHandlerStatusSuccess;
        }];
        cc.skipForwardCommand.preferredIntervals = @[@10];
        [cc.skipForwardCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
            LPVideoHostView *v = activeMediaHost;
            if (!v || !v.playingVideo) return MPRemoteCommandHandlerStatusNoSuchContent;
            double delta = [e isKindOfClass:MPSkipIntervalCommandEvent.class] ? ((MPSkipIntervalCommandEvent *)e).interval : 10.0;
            [v seekBy:delta announce:YES];
            return MPRemoteCommandHandlerStatusSuccess;
        }];
        cc.skipBackwardCommand.preferredIntervals = @[@10];
        [cc.skipBackwardCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
            LPVideoHostView *v = activeMediaHost;
            if (!v || !v.playingVideo) return MPRemoteCommandHandlerStatusNoSuchContent;
            double delta = [e isKindOfClass:MPSkipIntervalCommandEvent.class] ? ((MPSkipIntervalCommandEvent *)e).interval : 10.0;
            [v seekBy:-delta announce:YES];
            return MPRemoteCommandHandlerStatusSuccess;
        }];
        [cc.changePlaybackPositionCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
            LPVideoHostView *v = activeMediaHost;
            if (!v || !v.playingVideo || ![e isKindOfClass:MPChangePlaybackPositionCommandEvent.class])
                return MPRemoteCommandHandlerStatusNoSuchContent;
            [v seekTo:((MPChangePlaybackPositionCommandEvent *)e).positionTime];
            return MPRemoteCommandHandlerStatusSuccess;
        }];

        // Auto-pause local playback when AirPods / headphones disconnect (never interrupts AirPlay TV).
        static UInt32 prevTransport = 0;
        prevTransport = CurrentDefaultOutputTransport();
        AudioObjectPropertyAddress pa = {
            kAudioHardwarePropertyDefaultOutputDevice,
            kAudioObjectPropertyScopeGlobal,
            kAudioObjectPropertyElementMain
        };
        AudioObjectAddPropertyListenerBlock(kAudioObjectSystemObject, &pa, dispatch_get_main_queue(),
            ^(UInt32 inNumberAddresses, const AudioObjectPropertyAddress *inAddresses) {
                UInt32 curTr = CurrentDefaultOutputTransport();
                BOOL wasHeadphones = (prevTransport == kAudioDeviceTransportTypeBluetooth ||
                                      prevTransport == kAudioDeviceTransportTypeBluetoothLE ||
                                      prevTransport == kAudioDeviceTransportTypeUSB);
                BOOL nowBuiltIn = (curTr == kAudioDeviceTransportTypeBuiltIn);
                prevTransport = curTr;
                if (wasHeadphones && nowBuiltIn) {
                    LPVideoHostView *v = activeMediaHost;
                    if (v && v.playingVideo && ![v isAirPlayCasting] && [v isCurrentlyPlaying]) {
                        [v setPlaybackPlaying:NO];
                        [v flashCenterBadge:LPS("Paused · Headphones disconnected") persistent:NO];
                    }
                }
            });

        // Auto-pause local playback when Mac screen locks (AirPlay to TV continues uninterrupted).
        [NSDistributedNotificationCenter.defaultCenter addObserverForName:LPS("com.apple.screenIsLocked")
                                                                   object:nil queue:NSOperationQueue.mainQueue
                                                               usingBlock:^(NSNotification *n) {
            LPVideoHostView *v = activeMediaHost;
            if (v && v.playingVideo && ![v isAirPlayCasting] && [v isCurrentlyPlaying]) {
                [v setPlaybackPlaying:NO];
            }
        }];

        // Sync subtitle styling live if user updates macOS System Settings -> Accessibility -> Captions.
        [NSNotificationCenter.defaultCenter addObserverForName:(__bridge NSString *)kMACaptionAppearanceSettingsChangedNotification
                                                        object:nil queue:NSOperationQueue.mainQueue
                                                    usingBlock:^(NSNotification *n) {
            LPVideoHostView *v = activeMediaHost;
            if (v) { [v applySubtitleFont]; v.needsLayout = YES; }
        }];
    });
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        [LPVideoHostView setupRemoteCommandsOnce];
        self.wantsLayer = YES;
        _speed = 1.0f;
        _volume = 1.0f;
        _zoom = 1.0;
        _abStart = -1.0; _abEnd = -1.0;
        _pendingInitialSeekSec = -1.0;
        _showRemaining = [NSUserDefaults.standardUserDefaults boolForKey:LPS("videoShowRemaining")];
        _subSizeIdx = [NSUserDefaults.standardUserDefaults integerForKey:LPS("subtitleSizeIdx")];
        if (_subSizeIdx < 0 || _subSizeIdx > 2) _subSizeIdx = 1;

        _videoSurface = [[NSView alloc] initWithFrame:self.bounds];
        _videoSurface.wantsLayer = YES;
        _videoSurface.layer.masksToBounds = YES;
        _videoSurface.layer.backgroundColor = NSColor.blackColor.CGColor;
        [self addSubview:_videoSurface];

        // Subtle blurred ambient album-art backdrop behind audio player
        _ambientBg = [[NSImageView alloc] initWithFrame:self.bounds];
        _ambientBg.imageScaling = NSImageScaleAxesIndependently;
        _ambientBg.alphaValue = 0.0;
        _ambientBg.hidden = YES;
        [self addSubview:_ambientBg];

        // Audio album-art card
        _audioCard = [NSView new];
        _audioCard.hidden = YES;
        _artView = [NSImageView new];
        _artView.wantsLayer = YES;
        _artView.layer.cornerRadius = 16;
        _artView.layer.masksToBounds = YES;
        _artView.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.14].CGColor;
        _artView.layer.borderWidth = 1;
        _artView.imageScaling = NSImageScaleProportionallyUpOrDown;
        [_audioCard addSubview:_artView];
        _audioTitle = [NSTextField labelWithString:@""];
        _audioTitle.font = [NSFont systemFontOfSize:19 weight:NSFontWeightSemibold];
        _audioTitle.alignment = NSTextAlignmentCenter;
        _audioTitle.lineBreakMode = NSLineBreakByTruncatingTail;
        [_audioCard addSubview:_audioTitle];
        _audioSub = [NSTextField labelWithString:@""];
        _audioSub.font = [NSFont systemFontOfSize:13 weight:NSFontWeightRegular];
        _audioSub.textColor = NSColor.secondaryLabelColor;
        _audioSub.alignment = NSTextAlignmentCenter;
        _audioSub.lineBreakMode = NSLineBreakByTruncatingTail;
        [_audioCard addSubview:_audioSub];
        _audioMeta = [NSTextField labelWithString:@""];
        _audioMeta.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightMedium];
        _audioMeta.textColor = [NSColor colorWithRed:1.0 green:0.45 blue:0.47 alpha:0.9];
        _audioMeta.alignment = NSTextAlignmentCenter;
        [_audioCard addSubview:_audioMeta];
        [self addSubview:_audioCard];

        // Minimal AirPlay casting status card
        _airplayCard = [NSView new];
        _airplayCard.wantsLayer = YES;
        _airplayCard.layer.backgroundColor = [NSColor colorWithWhite:0.09 alpha:0.90].CGColor;
        _airplayCard.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.14].CGColor;
        _airplayCard.layer.borderWidth = 1;
        _airplayCard.layer.cornerRadius = 18;
        _airplayCard.hidden = YES;
        _airplayIcon = [NSImageView new];
        _airplayIcon.image = [LPSymbol(LPS("airplayvideo")) imageWithSymbolConfiguration:
                              [NSImageSymbolConfiguration configurationWithPointSize:40 weight:NSFontWeightLight]];
        _airplayIcon.contentTintColor = NSColor.controlAccentColor;
        [_airplayCard addSubview:_airplayIcon];
        _airplayTitle = [NSTextField labelWithString:LPS("")];
        _airplayTitle.font = [NSFont systemFontOfSize:16 weight:NSFontWeightSemibold];
        _airplayTitle.textColor = NSColor.whiteColor;
        _airplayTitle.alignment = NSTextAlignmentCenter;
        _airplayTitle.lineBreakMode = NSLineBreakByTruncatingTail;
        [_airplayCard addSubview:_airplayTitle];
        _airplayStatus = [NSTextField labelWithString:LPS("Playing on TV")];
        _airplayStatus.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightMedium];
        _airplayStatus.textColor = [NSColor colorWithWhite:1 alpha:0.74];
        _airplayStatus.alignment = NSTextAlignmentCenter;
        _airplayStatus.lineBreakMode = NSLineBreakByTruncatingTail;
        [_airplayCard addSubview:_airplayStatus];
        _airplayBackBtn = [NSButton buttonWithTitle:LPS("Play on Mac") target:self action:@selector(stopAirPlayCasting:)];
        _airplayBackBtn.controlSize = NSControlSizeRegular;
        _airplayBackBtn.refusesFirstResponder = YES;
        [_airplayCard addSubview:_airplayBackBtn];
        _airplayRetryBtn = [NSButton buttonWithTitle:LPS("Reconnect") target:self action:@selector(hitResetAirPlay:)];
        _airplayRetryBtn.controlSize = NSControlSizeRegular;
        _airplayRetryBtn.refusesFirstResponder = YES;
        _airplayRetryBtn.hidden = YES;
        [_airplayCard addSubview:_airplayRetryBtn];
        [self addSubview:_airplayCard];

        // Clean shadowed subtitle overlay
        _subLabel = [NSTextField wrappingLabelWithString:@""];
        _subLabel.alignment = NSTextAlignmentCenter;
        _subLabel.textColor = NSColor.whiteColor;
        _subLabel.wantsLayer = YES;
        _subLabel.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.36].CGColor;
        _subLabel.layer.cornerRadius = 7;
        NSShadow *subShadow = [NSShadow new];
        subShadow.shadowColor = [NSColor colorWithWhite:0 alpha:0.92];
        subShadow.shadowBlurRadius = 4.5;
        subShadow.shadowOffset = NSMakeSize(0, -1.5);
        _subLabel.shadow = subShadow;
        _subLabel.hidden = YES;
        [self applySubtitleFont];
        [self addSubview:_subLabel];

        // Subtle translucent action / 2x hold feedback pill
        _centerBadge = [NSView new];
        _centerBadge.wantsLayer = YES;
        _centerBadge.layer.backgroundColor = [NSColor colorWithWhite:0.08 alpha:0.80].CGColor;
        _centerBadge.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.16].CGColor;
        _centerBadge.layer.borderWidth = 1;
        _centerBadge.layer.cornerRadius = 15;
        _centerBadge.alphaValue = 0;
        _centerBadgeLabel = [NSTextField labelWithString:@""];
        _centerBadgeLabel.font = [NSFont monospacedDigitSystemFontOfSize:13 weight:NSFontWeightSemibold];
        _centerBadgeLabel.textColor = NSColor.whiteColor;
        _centerBadgeLabel.alignment = NSTextAlignmentCenter;
        [_centerBadge addSubview:_centerBadgeLabel];
        [self addSubview:_centerBadge];

        // Clickable "Resumed at MM:SS · Start Over" frosted pill
        _resumePill = [[NSVisualEffectView alloc] initWithFrame:NSZeroRect];
        _resumePill.material = NSVisualEffectMaterialHUDWindow;
        _resumePill.blendingMode = NSVisualEffectBlendingModeWithinWindow;
        _resumePill.state = NSVisualEffectStateActive;
        _resumePill.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        _resumePill.wantsLayer = YES;
        _resumePill.layer.cornerRadius = 15;
        _resumePill.layer.masksToBounds = YES;
        _resumePill.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.16].CGColor;
        _resumePill.layer.borderWidth = 1;
        _resumePill.alphaValue = 0;
        _resumePill.hidden = YES;
        _resumeLbl = [NSTextField labelWithString:@""];
        _resumeLbl.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
        _resumeLbl.textColor = [NSColor colorWithWhite:1 alpha:0.90];
        [_resumePill addSubview:_resumeLbl];
        _resumeStartOverBtn = [NSButton buttonWithTitle:LPS("Start Over") target:self action:@selector(hitStartOver:)];
        _resumeStartOverBtn.bordered = NO;
        _resumeStartOverBtn.refusesFirstResponder = YES;
        _resumeStartOverBtn.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
        _resumeStartOverBtn.contentTintColor = [NSColor colorWithRed:1.0 green:0.38 blue:0.42 alpha:1.0];
        [_resumePill addSubview:_resumeStartOverBtn];
        [self addSubview:_resumePill];

        // Interactive Live Text overlay for paused video frames
        _frameTextOverlay = [[NSVisualEffectView alloc] initWithFrame:NSZeroRect];
        _frameTextOverlay.material = NSVisualEffectMaterialHUDWindow;
        _frameTextOverlay.blendingMode = NSVisualEffectBlendingModeWithinWindow;
        _frameTextOverlay.state = NSVisualEffectStateActive;
        _frameTextOverlay.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        _frameTextOverlay.wantsLayer = YES;
        _frameTextOverlay.layer.cornerRadius = 16;
        _frameTextOverlay.layer.masksToBounds = YES;
        _frameTextOverlay.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.18].CGColor;
        _frameTextOverlay.layer.borderWidth = 1;
        _frameTextOverlay.hidden = YES;
        _frameTextHdr = [NSTextField labelWithString:LPS("Text in Frame")];
        _frameTextHdr.font = [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold];
        _frameTextHdr.textColor = NSColor.whiteColor;
        [_frameTextOverlay addSubview:_frameTextHdr];
        _frameTextCopyBtn = [NSButton buttonWithTitle:LPS("Copy All") target:self action:@selector(hitCopyAllFrameText:)];
        _frameTextCopyBtn.controlSize = NSControlSizeSmall;
        _frameTextCopyBtn.bezelColor = NSColor.controlAccentColor;
        [_frameTextOverlay addSubview:_frameTextCopyBtn];
        _frameTextCloseBtn = [NSButton buttonWithImage:LPSymbol(LPS("xmark")) target:self action:@selector(hitCloseFrameText:)];
        _frameTextCloseBtn.bordered = NO;
        _frameTextCloseBtn.contentTintColor = [NSColor colorWithWhite:1 alpha:0.75];
        [_frameTextOverlay addSubview:_frameTextCloseBtn];
        _frameTextScroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
        _frameTextScroll.drawsBackground = NO;
        _frameTextScroll.hasVerticalScroller = YES;
        _frameTextView = [[NSTextView alloc] initWithFrame:NSZeroRect];
        _frameTextView.editable = NO;
        _frameTextView.selectable = YES;
        _frameTextView.drawsBackground = NO;
        _frameTextView.font = [NSFont systemFontOfSize:13 weight:NSFontWeightRegular];
        _frameTextView.textColor = NSColor.whiteColor;
        _frameTextView.textContainerInset = NSMakeSize(8, 8);
        _frameTextView.autoresizingMask = NSViewWidthSizable;
        _frameTextScroll.documentView = _frameTextView;
        [_frameTextOverlay addSubview:_frameTextScroll];
        [self addSubview:_frameTextOverlay];

        // Floating hover preview card above scrubber
        _previewCard = [[LPScrubPreviewView alloc] initWithFrame:NSMakeRect(0, 0, 172, 116)];
        _previewCard.hidden = YES;
        [self addSubview:_previewCard];

        // Frosted two-tier Apple-native macOS HUD capsule
        _hud = [[NSVisualEffectView alloc] initWithFrame:NSZeroRect];
        _hud.material = NSVisualEffectMaterialHUDWindow;
        _hud.blendingMode = NSVisualEffectBlendingModeWithinWindow;
        _hud.state = NSVisualEffectStateActive;
        _hud.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        _hud.wantsLayer = YES;
        _hud.layer.cornerRadius = 18;
        _hud.layer.masksToBounds = YES;
        _hud.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.16].CGColor;
        _hud.layer.borderWidth = 1;
        _hud.shadow = ({ NSShadow *sh = [NSShadow new]; sh.shadowColor = [NSColor colorWithWhite:0 alpha:0.45]; sh.shadowBlurRadius = 18; sh.shadowOffset = NSMakeSize(0, -6); sh; });

        _elapsedLabel = [NSTextField labelWithString:LPS("0:00")];
        _elapsedLabel.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightMedium];
        _elapsedLabel.textColor = [NSColor colorWithWhite:1 alpha:0.88];
        _elapsedLabel.alignment = NSTextAlignmentLeft;
        [_hud addSubview:_elapsedLabel];

        _scrubber = [LPScrubberView new];
        __weak LPVideoHostView *weakSelf = self;
        _scrubber.onSeek = ^(double sec, BOOL dragging) {
            LPVideoHostView *s = weakSelf;
            if (!s) return;
            BOOL casting = (s->_hlsServer != nil || [s isAirPlayCasting] || [s isChromecastCasting]);
            if (casting && dragging) {
                s->_scrubber.currentTime = sec;
                s->_scrubber.needsDisplay = YES;
                s->_elapsedLabel.stringValue = LPFormatDuration(sec);
                CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
                if (now - s->_lastCastSeekAt >= 0.25) {
                    s->_lastCastSeekAt = now;
                    [s seekTo:sec tolerant:YES];
                }
            } else {
                [s seekTo:sec tolerant:casting];
            }
            [s showHudTemporarily];
        };
        _scrubber.onHover = ^(double sec, CGFloat xInScrubber, BOOL visible) {
            [weakSelf handleScrubHoverAtSeconds:sec xInScrubber:xInScrubber visible:visible];
        };
        _scrubber.onTrimChange = ^(double startSec, double endSec, double previewSec) {
            LPVideoHostView *s = weakSelf;
            if (!s) return;
            [s seekTo:previewSec];
            [s updateTrimLabel];
        };
        [_hud addSubview:_scrubber];

        _remainBtn = [NSButton buttonWithTitle:LPS("0:00") target:self action:@selector(toggleRemainingTime:)];
        _remainBtn.bordered = NO;
        _remainBtn.refusesFirstResponder = YES;
        _remainBtn.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightMedium];
        _remainBtn.contentTintColor = [NSColor colorWithWhite:1 alpha:0.78];
        _remainBtn.alignment = NSTextAlignmentRight;
        _remainBtn.toolTip = LPS("Click to toggle total / remaining time");
        [_hud addSubview:_remainBtn];

        LPHudButton *(^mkBtn)(const char *, CGFloat, const char *, SEL) = ^LPHudButton *(const char *sym, CGFloat pt, const char *tip, SEL sel) {
            LPHudButton *b = [[LPHudButton alloc] initWithFrame:NSMakeRect(0, 0, 32, 30)];
            b.image = LPSymbol(LPS(sym));
            b.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:pt weight:NSFontWeightMedium];
            b.contentTintColor = NSColor.whiteColor;
            b.target = self;
            b.action = sel;
            NSString *tipStr = LPS(tip);
            b.toolTip = tipStr;
            [b setAccessibilityLabel:tipStr];
            [_hud addSubview:b];
            return b;
        };

        _speedBtn = [[LPHudButton alloc] initWithFrame:NSMakeRect(0, 0, 40, 26)];
        _speedBtn.title = LPS("1×");
        _speedBtn.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightSemibold];
        _speedBtn.contentTintColor = [NSColor colorWithWhite:1 alpha:0.90];
        _speedBtn.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:0.10].CGColor;
        _speedBtn.target = self;
        _speedBtn.action = @selector(cycleSpeed:);
        _speedBtn.toolTip = LPS("Playback speed ([ / ]) — click to cycle");
        _speedBtn.hidden = YES;
        [_hud addSubview:_speedBtn];

        _tracksBtn = mkBtn("captions.bubble", 14.5, "Audio, Subtitles & Chapters", @selector(showTracksMenu:));

        _back10Btn = mkBtn("gobackward.10", 15.5, "Back 10s (J)", @selector(hitBack10:));
        _playBtn   = mkBtn("pause.fill", 20.0, "Play / Pause (Space / K)", @selector(togglePlay:));
        _fwd10Btn  = mkBtn("goforward.10", 15.5, "Forward 10s (L)", @selector(hitFwd10:));

        _muteBtn = mkBtn("speaker.wave.2.fill", 14.0, "Mute (M)", @selector(toggleMute:));
        _volBar = [LPVolumeBar new];
        _volBar.toolTip = LPS("Volume (up to 200% boost, ⌥↑ / ⌥↓)");
        _volBar.onChange = ^(float v) { [weakSelf applyVolume:v announce:NO]; };
        [_hud addSubview:_volBar];

        _routePicker = [[AVRoutePickerView alloc] initWithFrame:NSMakeRect(0, 0, 28, 28)];
        _routePicker.delegate = self;
        _routePicker.routePickerButtonBordered = NO;
        [_routePicker setRoutePickerButtonColor:NSColor.whiteColor forState:AVRoutePickerViewButtonStateNormal];
        [_routePicker setRoutePickerButtonColor:NSColor.controlAccentColor forState:AVRoutePickerViewButtonStateActive];
        _routePicker.toolTip = LPS("AirPlay / Cast");
        [_hud addSubview:_routePicker];

        _routeDetector = [AVRouteDetector new];
        _routeDetObs = [NSNotificationCenter.defaultCenter addObserverForName:AVRouteDetectorMultipleRoutesDetectedDidChangeNotification
                                                                       object:_routeDetector queue:NSOperationQueue.mainQueue
                                                                   usingBlock:^(NSNotification *n) {
            LPVideoHostView *s = weakSelf;
            if (!s) return;
            CGFloat alpha = ([s isAirPlayCasting] || s->_routeDetector.multipleRoutesDetected) ? 1.0 : 0.55;
            s->_routePicker.alphaValue = alpha;
            s->_airplayBtn.alphaValue = alpha;
            LPUpdateToolbarForContext([s ownerHost]);
        }];

        _airplayBtn = mkBtn("airplayvideo", 14.0, "AirPlay / Cast", @selector(hitCastRemux:));
        _airplayBtn.hidden = YES;

        _castBtn = [[LPHudButton alloc] initWithFrame:NSMakeRect(0, 0, 32, 30)];
        _castBtn.image = LPCastGlyphImage(NO);
        _castBtn.contentTintColor = NSColor.whiteColor;
        _castBtn.target = self;
        _castBtn.action = @selector(hitChromecastBtn:);
        _castBtn.toolTip = LPS("Cast to Chromecast / Google TV");
        [_castBtn setAccessibilityLabel:_castBtn.toolTip];
        _castBtn.hidden = ![[LPCastManager shared] hasDevices];
        [_hud addSubview:_castBtn];

        _castDevObs = [NSNotificationCenter.defaultCenter addObserverForName:LPCastDevicesDidChangeNotification
                                                                      object:nil queue:NSOperationQueue.mainQueue
                                                                  usingBlock:^(NSNotification *n) {
            LPVideoHostView *s = weakSelf;
            if (!s) return;
            s.needsLayout = YES;
        }];

        _fsBtn = mkBtn("arrow.up.left.and.arrow.down.right", 13.5, "Full Screen (F)", @selector(toggleFullScreenBtn:));

        // Inline Trim controls (shown in bottom row when _trimMode == YES)
        _trimInfoLabel = [NSTextField labelWithString:LPS("")];
        _trimInfoLabel.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
        _trimInfoLabel.textColor = [NSColor colorWithRed:0.98 green:0.78 blue:0.25 alpha:1.0];
        _trimInfoLabel.hidden = YES;
        [_hud addSubview:_trimInfoLabel];

        _trimCancelBtn = [NSButton buttonWithTitle:LPS("Cancel") target:self action:@selector(cancelTrim:)];
        _trimCancelBtn.controlSize = NSControlSizeSmall;
        _trimCancelBtn.refusesFirstResponder = YES;
        _trimCancelBtn.toolTip = LPS("Cancel trim (Esc)");
        _trimCancelBtn.hidden = YES;
        [_hud addSubview:_trimCancelBtn];

        _trimSaveBtn = [NSButton buttonWithTitle:LPS("Save Trim") target:self action:@selector(saveTrim:)];
        _trimSaveBtn.controlSize = NSControlSizeSmall;
        _trimSaveBtn.bezelColor = NSColor.controlAccentColor;
        _trimSaveBtn.refusesFirstResponder = YES;
        _trimSaveBtn.toolTip = LPS("Save lossless trim (Return)");
        _trimSaveBtn.hidden = YES;
        [_hud addSubview:_trimSaveBtn];

        [self addSubview:_hud];

        [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
            options:NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved |
                    NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect owner:self userInfo:nil]];
    }
    return self;
}

- (void)dealloc {
    if (_routeDetObs) { [NSNotificationCenter.defaultCenter removeObserver:_routeDetObs]; _routeDetObs = nil; }
    if (_castDevObs) { [NSNotificationCenter.defaultCenter removeObserver:_castDevObs]; _castDevObs = nil; }
    _routeDetector.routeDetectionEnabled = NO;
    [self stop];
}

- (BOOL)playingVideo { return _path.length > 0 && !self.hidden && !_photoCasting && !_castPhotoMode; }
- (BOOL)isAudioOnly { return _audioOnly; }
- (NSString *)currentPath { return _path; }
- (BOOL)isAirPlayCasting { return (_avPlayer != nil && _avPlayer.isExternalPlaybackActive); }
- (BOOL)isChromecastCasting { return (_castSession != nil && _castSession.isConnected); }
- (BOOL)hasAirPlayRoutes { return (_routeDetector && _routeDetector.multipleRoutesDetected); }
- (BOOL)hasActiveHlsOrAirPlay { return (_hlsServer != nil || [self isAirPlayCasting] || [self isChromecastCasting]); }
- (BOOL)isLooping { return _loop; }
- (float)currentSpeed { return _speed; }
- (void)setPlaybackSpeed:(float)speed { [self applySpeed:speed announce:YES]; }
- (BOOL)isBuffering {
    if ([self isChromecastCasting]) return _castSession.isBuffering;
    return (!_engine && _avPlayer != nil &&
            _avPlayer.timeControlStatus == AVPlayerTimeControlStatusWaitingToPlayAtSpecifiedRate);
}
- (BOOL)needsHlsForAirPlay {
    if (_audioOnly || _hlsServer != nil || !_path.length) return NO;
    if (_isDemuxed) return YES;
    return (_externalSubsEnabled && _externalSubs.count > 0 && !LPIsPhotoURI(_path) && !LPIsStreamURL(_path));
}

- (void)setSleepPrevented:(BOOL)prevent {
    BOOL remoteCast = [self isAirPlayCasting] || [self isChromecastCasting];
    NSInteger wantKind = (prevent && (!_audioOnly || remoteCast)) ? (remoteCast ? 2 : 1) : 0;
    if (wantKind == _sleepAssertionKind) return;
    if (_sleepAssertionKind != 0) {
        IOPMAssertionRelease(_sleepAssertion);
        _sleepAssertionKind = 0;
    }
    if (wantKind != 0) {
        CFStringRef type = (wantKind == 2) ? kIOPMAssertionTypePreventUserIdleSystemSleep
                                           : kIOPMAssertionTypePreventUserIdleDisplaySleep;
        CFStringRef reason = (wantKind == 2) ? CFSTR("Redroom AirPlay streaming")
                                             : CFSTR("Redroom video playback");
        if (IOPMAssertionCreateWithName(type, kIOPMAssertionLevelOn, reason, &_sleepAssertion) == kIOReturnSuccess)
            _sleepAssertionKind = wantKind;
    }
}

- (void)applySubtitleFont {
    static const CGFloat sizes[3] = {16.0, 21.0, 27.0};
    CGFloat base = sizes[MIN(2, MAX(0, _subSizeIdx))];
    // Blend with macOS System Settings -> Accessibility -> Captions preferences
    CGFloat rel = MACaptionAppearanceGetRelativeCharacterSize(kMACaptionAppearanceDomainUser, NULL);
    if (rel > 0.4 && rel < 3.0) base = MAX(13.0, MIN(42.0, base * rel));
    _subLabel.font = [NSFont systemFontOfSize:base weight:NSFontWeightSemibold];

    MACaptionAppearanceBehavior fgBeh = kMACaptionAppearanceBehaviorUseValue;
    CGColorRef fg = MACaptionAppearanceCopyForegroundColor(kMACaptionAppearanceDomainUser, &fgBeh);
    if (fg) {
        CGFloat fgOp = MACaptionAppearanceGetForegroundOpacity(kMACaptionAppearanceDomainUser, NULL);
        NSColor *c = [NSColor colorWithCGColor:fg];
        _subLabel.textColor = (c && fgOp > 0.05) ? [c colorWithAlphaComponent:fgOp] : NSColor.whiteColor;
        CGColorRelease(fg);
    } else {
        _subLabel.textColor = NSColor.whiteColor;
    }
    CGColorRef bg = MACaptionAppearanceCopyBackgroundColor(kMACaptionAppearanceDomainUser, NULL);
    CGFloat bgOp = MACaptionAppearanceGetBackgroundOpacity(kMACaptionAppearanceDomainUser, NULL);
    if (bg && bgOp >= 0.0) {
        NSColor *bc = [NSColor colorWithCGColor:bg];
        _subLabel.layer.backgroundColor = bc ? [bc colorWithAlphaComponent:MIN(0.85, bgOp)].CGColor
                                             : [NSColor colorWithWhite:0 alpha:0.36].CGColor;
        CGColorRelease(bg);
    } else {
        _subLabel.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.36].CGColor;
    }
    MACaptionAppearanceTextEdgeStyle edge = MACaptionAppearanceGetTextEdgeStyle(kMACaptionAppearanceDomainUser, NULL);
    NSShadow *sh = [NSShadow new];
    sh.shadowColor = [NSColor colorWithWhite:0 alpha:(edge == kMACaptionAppearanceTextEdgeStyleNone ? 0.0 : 0.92)];
    sh.shadowBlurRadius = (edge == kMACaptionAppearanceTextEdgeStyleUniform) ? 2.5 : 4.5;
    sh.shadowOffset = NSMakeSize(0, -1.5);
    _subLabel.shadow = sh;
}

- (void)flashCenterBadge:(NSString *)text persistent:(BOOL)persistent {
    [_badgeTimer invalidate];
    _badgeTimer = nil;
    if (!text.length) {
        _centerBadge.animator.alphaValue = 0;
        return;
    }
    _centerBadgeLabel.stringValue = text;
    self.needsLayout = YES;
    [self layoutSubtreeIfNeeded];
    _centerBadge.alphaValue = 1.0;
    if (!persistent) {
        __weak LPVideoHostView *weakSelf = self;
        _badgeTimer = [NSTimer scheduledTimerWithTimeInterval:0.75 repeats:NO block:^(NSTimer *t) {
            LPVideoHostView *s = weakSelf;
            if (s) s->_centerBadge.animator.alphaValue = 0.0;
        }];
    }
}

- (CGFloat)zoomScale { return _zoom; }

- (LPHost *)ownerHost {
    id d = self.window.delegate;
    return [d isKindOfClass:LPHost.class] ? (LPHost *)d : host;
}

- (void)activateAsMediaFocus {
    if (_compactMode || !self.playingVideo) return;
    activeMediaHost = self;
    [self syncNowPlayingInfo];
}

- (void)updateZoomToolbarLabel {
    if (_compactMode || _audioOnly) return;
    LPHost *owner = [self ownerHost];
    if (!owner) return;
    NSString *lbl = (_zoom <= 1.005) ? LPS("Fit") : LPFmt("%.0f%%", _zoom * 100.0);
    owner.buttons[LPS("zoom")].title = lbl;
    LPUpdateToolbarForContext(owner);
}

- (void)setZoomLevel:(CGFloat)newZoom anchor:(NSPoint)anchor announce:(BOOL)announce {
    if (_audioOnly || !self.playingVideo) return;
    CGFloat prevZoom = _zoom;
    CGFloat clamped = MAX(1.0, MIN(8.0, newZoom));
    if (clamped <= 1.005) {
        if (prevZoom > 1.005) LPHaptic(NSHapticFeedbackPatternAlignment);
        _zoom = 1.0;
        _panX = 0;
        _panY = 0;
    } else {
        NSRect b = _videoSurface.bounds;
        CGFloat dx = anchor.x - NSMidX(b);
        CGFloat dy = anchor.y - NSMidY(b);
        CGFloat ratio = clamped / MAX(1.0, _zoom);
        _panX = dx - (dx - _panX) * ratio;
        _panY = dy - (dy - _panY) * ratio;
        _zoom = clamped;
    }
    [self applyLayerTransform];
    [self updateZoomToolbarLabel];
    if (announce) {
        NSString *badge = (_zoom <= 1.005) ? @"Fit" : [NSString stringWithFormat:@"%.0f%%", _zoom * 100.0];
        [self flashCenterBadge:badge persistent:NO];
    }
}

- (void)setCinemaChromeVisible:(BOOL)visible {
    if (_compactMode || !self.window) return;
    BOOL effective = visible || _audioOnly || _trimMode || !_airplayCard.hidden || !_frameTextOverlay.hidden;
    LPSetWindowCinemaChrome(self.window, effective);
}

- (void)showResumePillAtSeconds:(double)sec {
    [_resumeTimer invalidate];
    _resumeTimer = nil;
    if (_compactMode || sec < 5.0) return;
    _resumeLbl.stringValue = [LPS("Resumed at ") stringByAppendingString:LPFormatDuration(sec)];
    _resumePill.hidden = NO;
    self.needsLayout = YES;
    [self layoutSubtreeIfNeeded];
    _resumePill.alphaValue = 0.0;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.16;
        self->_resumePill.animator.alphaValue = 1.0;
    } completionHandler:nil];
    __weak LPVideoHostView *weakSelf = self;
    _resumeTimer = [NSTimer scheduledTimerWithTimeInterval:4.5 repeats:NO block:^(NSTimer *t) {
        [weakSelf hideResumePill];
    }];
}

- (void)hideResumePill {
    [_resumeTimer invalidate];
    _resumeTimer = nil;
    if (_resumePill.hidden) return;
    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.18;
        self->_resumePill.animator.alphaValue = 0.0;
    } completionHandler:^{
        if (self->_resumePill.alphaValue < 0.02) self->_resumePill.hidden = YES;
    }];
}

- (void)hitStartOver:(id)sender {
    [self hideResumePill];
    LPHaptic(NSHapticFeedbackPatternAlignment);
    if (_path.length) SaveResumePosition(_path, 0, [self durationSeconds]);
    [self seekTo:0];
    [self flashCenterBadge:LPS("0:00 · Started Over") persistent:NO];
}

- (void)dismissFrameTextOverlay {
    if (_frameTextOverlay.hidden) return;
    _frameTextOverlay.hidden = YES;
    _frameTextView.string = @"";
}

- (void)hitCloseFrameText:(id)sender { [self dismissFrameTextOverlay]; }

- (void)hitCopyAllFrameText:(id)sender {
    NSString *s = _frameTextView.string;
    if (!s.length) return;
    NSPasteboard *pb = NSPasteboard.generalPasteboard;
    [pb clearContents];
    [pb setString:s forType:NSPasteboardTypeString];
    LPHaptic(NSHapticFeedbackPatternGeneric);
    LPToastCOnHost([self ownerHost], "Copied frame text");
    [self dismissFrameTextOverlay];
}

- (void)toggleLiveTextOnPausedFrame {
    if (_audioOnly || !self.playingVideo) return;
    if (!_frameTextOverlay.hidden) { [self dismissFrameTextOverlay]; return; }
    if ([self isCurrentlyPlaying]) [self setPlaybackPlaying:NO];
    [self setCinemaChromeVisible:YES];
    CGImageRef cg = [self copyCurrentFrameImage];
    if (!cg) {
        LPToastCOnHost([self ownerHost], "Couldn’t capture video frame");
        return;
    }
    LPToastCOnHost([self ownerHost], "Scanning text in frame…");
    uint64_t gen = _openGen;
    __weak LPVideoHostView *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        VNRecognizeTextRequest *req = [VNRecognizeTextRequest new];
        req.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        req.usesLanguageCorrection = YES;
        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCGImage:cg options:@{}];
        [handler performRequests:@[req] error:nil];
        CGImageRelease(cg);
        NSMutableArray<NSString *> *lines = [NSMutableArray array];
        for (VNRecognizedTextObservation *obs in req.results) {
            NSString *txt = [obs topCandidates:1].firstObject.string;
            if (txt.length) [lines addObject:txt];
        }
        NSString *joined = [lines componentsJoinedByString:@"\n"];
        dispatch_async(dispatch_get_main_queue(), ^{
            LPVideoHostView *s = weakSelf;
            if (!s || s->_openGen != gen || !s.playingVideo) return;
            if (!joined.length) {
                LPToastCOnHost([s ownerHost], "No text found in frame");
                return;
            }
            s->_frameTextView.string = joined;
            s->_frameTextOverlay.hidden = NO;
            s.needsLayout = YES;
            [s layoutSubtreeIfNeeded];
            [s.window makeFirstResponder:s->_frameTextView];
            LPHaptic(NSHapticFeedbackPatternGeneric);
        });
    });
}

- (void)adjustZoom:(NSString *)command amount:(double)amount {
    if (_audioOnly || !self.playingVideo) return;
    NSRect b = _videoSurface.bounds;
    NSPoint center = NSMakePoint(NSMidX(b), NSMidY(b));
    if ([command isEqual:LPS("fit")]) {
        [self setZoomLevel:1.0 anchor:center announce:YES];
    } else if ([command isEqual:LPS("zoomIn")]) {
        [self setZoomLevel:_zoom * 1.35 anchor:center announce:YES];
    } else if ([command isEqual:LPS("zoomOut")]) {
        [self setZoomLevel:_zoom / 1.35 anchor:center announce:YES];
    } else if ([command isEqual:LPS("100")]) {
        CGSize nat = CGSizeZero;
        if (_engine) nat = _engine.videoSize;
        else if (_avPlayer.currentItem) {
            AVAssetTrack *vt = [_avPlayer.currentItem.asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
            if (vt) nat = CGSizeApplyAffineTransform(vt.naturalSize, vt.preferredTransform);
            nat = CGSizeMake(fabs(nat.width), fabs(nat.height));
        }
        CGFloat scale = self.window.backingScaleFactor ?: 2.0;
        CGFloat target = 2.0;
        if (nat.width > 0 && nat.height > 0 && b.size.width > 0 && b.size.height > 0) {
            CGFloat fitScale = MIN(b.size.width / nat.width, b.size.height / nat.height);
            CGFloat actualZoom = (1.0 / scale) / MAX(0.001, fitScale);
            target = actualZoom > 1.05 ? actualZoom : 2.0;
        }
        [self setZoomLevel:target anchor:center announce:YES];
    } else if ([command isEqual:LPS("percent")] && amount > 0) {
        [self setZoomLevel:MAX(1.0, amount / 100.0) anchor:center announce:YES];
    } else if ([command isEqual:LPS("toggle")]) {
        [self setZoomLevel:(_zoom > 1.1 ? 1.0 : 2.5) anchor:center announce:YES];
    }
}

- (void)setPlaybackPlaying:(BOOL)playing {
    if (!self.playingVideo) return;
    if (playing) [self dismissFrameTextOverlay];
    _wantsPlay = playing;
    if ([self isChromecastCasting]) {
        if (playing) [_castSession play]; else [_castSession pause];
    } else if (playing) {
        if (_engine) [_engine play];
        else {
            [_avPlayer play];
            if (fabsf(_speed - 1.0f) > 0.01f) _avPlayer.rate = _speed;
        }
    } else {
        if (_engine) [_engine pause];
        else [_avPlayer pause];
    }
    [self updateAirPlayCard];
    [self updateUI];
}

- (void)setMutedState:(BOOL)muted {
    _muted = muted;
    if (_engine) _engine.muted = _muted;
    if (_avPlayer) _avPlayer.muted = _muted;
    _muteBtn.image = LPSymbol(_muted ? LPS("speaker.slash.fill") : LPS("speaker.wave.2.fill"));
}

- (BOOL)isMutedState { return _muted; }
- (BOOL)isPlayingState { return [self isCurrentlyPlaying]; }
- (double)currentPlaybackTime { return [self currentSeconds]; }
- (void)seekToPlaybackTime:(double)seconds { [self seekTo:seconds]; }

- (void)applyLayerTransform {
    CALayer *layer = _avLayer ?: _engine.displayLayer;
    if (!layer) return;
    NSRect b = _videoSurface.bounds;
    _zoom = MAX(1.0, MIN(8.0, _zoom));
    CGFloat maxX = b.size.width * (_zoom - 1.0) * 0.5;
    CGFloat maxY = b.size.height * (_zoom - 1.0) * 0.5;
    _panX = MAX(-maxX, MIN(maxX, _panX));
    _panY = MAX(-maxY, MIN(maxY, _panY));

    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.transform = CATransform3DIdentity;
    layer.frame = b;
    if (_avLayer) _avLayer.videoGravity = (_aspectMode == 1) ? AVLayerVideoGravityResizeAspectFill : AVLayerVideoGravityResizeAspect;
    if (_engine) _engine.displayLayer.videoGravity = (_aspectMode == 1) ? AVLayerVideoGravityResizeAspectFill : AVLayerVideoGravityResizeAspect;

    CATransform3D xf = CATransform3DIdentity;
    if (_zoom > 1.0001) {
        xf = CATransform3DTranslate(xf, _panX, _panY, 0);
        xf = CATransform3DScale(xf, _zoom, _zoom, 1);
    }
    if (_rotQuarter % 4 != 0) {
        CGFloat rad = -(CGFloat)(_rotQuarter % 4) * (CGFloat)M_PI_2;
        xf = CATransform3DRotate(xf, rad, 0, 0, 1);
        if (_rotQuarter % 2 == 1 && b.size.width > 0 && b.size.height > 0) {
            CGFloat s = MIN(b.size.width / b.size.height, b.size.height / b.size.width);
            xf = CATransform3DScale(xf, s, s, 1);
        }
    }
    if (_aspectMode >= 2 && b.size.width > 0 && b.size.height > 0) {
        static const CGFloat ratios[5] = {0, 0, 16.0/9.0, 4.0/3.0, 2.35};
        CGFloat targetAR = ratios[_aspectMode];
        CGFloat curAR = b.size.width / b.size.height;
        if (targetAR > curAR) xf = CATransform3DScale(xf, 1.0, curAR / targetAR, 1.0);
        else xf = CATransform3DScale(xf, targetAR / curAR, 1.0, 1.0);
    }
    layer.transform = xf;
    [CATransaction commit];
}

- (void)layout {
    [super layout];
    NSRect b = self.bounds;
    _videoSurface.frame = b;
    _ambientBg.frame = b;
    [self applyLayerTransform];

    if (!_resumePill.hidden) {
        CGFloat topInset = self.safeAreaInsets.top;
        NSSize ls = _resumeLbl.fittingSize;
        NSSize bs = _resumeStartOverBtn.fittingSize;
        CGFloat pw = ls.width + bs.width + 38, ph = 30;
        _resumePill.frame = NSMakeRect(floor(NSMidX(b) - pw / 2), NSMaxY(b) - topInset - ph - 14, pw, ph);
        _resumeLbl.frame = NSMakeRect(14, floor((ph - ls.height) / 2), ls.width + 2, ls.height);
        _resumeStartOverBtn.frame = NSMakeRect(14 + ls.width + 12, floor((ph - bs.height) / 2), bs.width + 4, bs.height);
    }

    if (!_frameTextOverlay.hidden) {
        CGFloat ow = MIN(520, MAX(300, b.size.width - 80));
        CGFloat oh = MIN(320, MAX(170, b.size.height - 200));
        _frameTextOverlay.frame = NSMakeRect(floor(NSMidX(b) - ow / 2), floor(NSMidY(b) - oh / 2 + 20), ow, oh);
        _frameTextHdr.frame = NSMakeRect(16, oh - 34, ow - 140, 20);
        _frameTextCopyBtn.frame = NSMakeRect(ow - 114, oh - 36, 74, 24);
        _frameTextCloseBtn.frame = NSMakeRect(ow - 34, oh - 35, 22, 22);
        _frameTextScroll.frame = NSMakeRect(10, 12, ow - 20, oh - 54);
    }

    if (!_audioCard.hidden) {
        CGFloat cw = MIN(420, b.size.width - 40), ch = 340;
        _audioCard.frame = NSMakeRect(floor(NSMidX(b) - cw / 2), floor(NSMidY(b) - ch / 2 + 34), cw, ch);
        _artView.frame = NSMakeRect(floor((cw - 220) / 2), ch - 224, 220, 220);
        _audioTitle.frame = NSMakeRect(0, 76, cw, 24);
        _audioSub.frame = NSMakeRect(0, 52, cw, 18);
        _audioMeta.frame = NSMakeRect(0, 28, cw, 16);
    }

    if (!_airplayCard.hidden) {
        CGFloat cw = MIN(380, b.size.width - 40), ch = 204;
        _airplayCard.frame = NSMakeRect(floor(NSMidX(b) - cw / 2), floor(NSMidY(b) - ch / 2 + 24), cw, ch);
        _airplayIcon.frame = NSMakeRect(floor((cw - 56) / 2), ch - 74, 56, 48);
        _airplayTitle.frame = NSMakeRect(20, ch - 108, cw - 40, 24);
        _airplayStatus.frame = NSMakeRect(20, ch - 134, cw - 40, 20);
        if (_airplayRetryBtn.hidden) {
            _airplayBackBtn.frame = NSMakeRect(floor((cw - 124) / 2), 20, 124, 30);
        } else {
            _airplayBackBtn.frame = NSMakeRect(floor(cw / 2) - 130, 20, 122, 30);
            _airplayRetryBtn.frame = NSMakeRect(floor(cw / 2) + 8, 20, 126, 30);
        }
    }

    // Clean Apple-native frosted HUD capsule (70pt tall; adapts compactly for side-by-side tiles)
    BOOL compact = _compactMode || b.size.width < 480;
    CGFloat hw = compact ? MIN(420, MAX(190, b.size.width - 20)) : MIN(600, MAX(420, b.size.width - 40));
    CGFloat hudY = _compactMode ? 48 : 20;
    _hud.frame = NSMakeRect(floor(NSMidX(b) - hw / 2), hudY, hw, 70);

    // Top row: elapsed | full-width scrubber | clickable total/remaining
    _elapsedLabel.frame = NSMakeRect(14, 44, 48, 16);
    _remainBtn.frame = NSMakeRect(hw - 68, 43, 54, 18);
    _scrubber.frame = NSMakeRect(62, 40, MAX(40, hw - 132), 24);

    // Bottom row: Apple TV / QuickTime symmetric layout
    // Left: Mute + Volume (+ subtle speed pill only when != 1x)
    // Center: Back 10s + Play/Pause + Forward 10s
    // Right: Audio/Subtitles + AirPlay + Full Screen
    BOOL trimming = _trimMode && !compact;
    BOOL showSpeedPill = !trimming && !compact && (fabsf(_speed - 1.0f) > 0.01f);
    _speedBtn.hidden = !showSpeedPill;
    _tracksBtn.hidden = trimming || compact;
    _back10Btn.hidden = trimming || compact;
    _fwd10Btn.hidden = trimming || compact;
    _muteBtn.hidden = trimming;
    _volBar.hidden = trimming || (hw < 240);
    BOOL useDemuxCastBtn = [self needsHlsForAirPlay];
    _routePicker.hidden = trimming || compact || useDemuxCastBtn;
    _airplayBtn.hidden = trimming || compact || !useDemuxCastBtn;
    BOOL showCast = !trimming && !compact && ([[LPCastManager shared] hasDevices] || [self isChromecastCasting]);
    _castBtn.hidden = !showCast;
    if (showCast) {
        BOOL activeCast = [self isChromecastCasting];
        _castBtn.image = LPCastGlyphImage(activeCast);
        _castBtn.contentTintColor = activeCast ? NSColor.controlAccentColor : NSColor.whiteColor;
    }
    _fsBtn.hidden = trimming || _compactMode || _audioOnly;
    _trimInfoLabel.hidden = !trimming;
    _trimCancelBtn.hidden = !trimming;
    _trimSaveBtn.hidden = !trimming;

    if (trimming) {
        _playBtn.frame = NSMakeRect(12, 6, 36, 32);
        _trimSaveBtn.frame = NSMakeRect(hw - 94, 10, 82, 24);
        _trimCancelBtn.frame = NSMakeRect(hw - 166, 10, 66, 24);
        _trimInfoLabel.frame = NSMakeRect(54, 13, MAX(80, hw - 226), 18);
    } else if (compact) {
        _playBtn.frame = NSMakeRect(10, 5, 36, 32);
        CGFloat rx = hw - 10;
        if (!_fsBtn.hidden) { rx -= 30; _fsBtn.frame = NSMakeRect(rx, 7, 30, 28); rx -= 2; }
        if (!_volBar.hidden) { rx -= 64; _volBar.frame = NSMakeRect(rx, 10, 60, 22); rx -= 4; }
        rx -= 32; _muteBtn.frame = NSMakeRect(rx, 7, 32, 28);
    } else {
        // Left cluster: Mute + Volume (+ active speed pill only when != 1x)
        CGFloat lx = 12;
        _muteBtn.frame = NSMakeRect(lx, 7, 32, 28); lx += 34;
        _volBar.frame = NSMakeRect(lx, 10, 74, 22); lx += 80;
        if (showSpeedPill) { _speedBtn.frame = NSMakeRect(lx, 9, 40, 24); }

        // Center transport cluster (dead center; play triangle optically nudged when paused)
        CGFloat cx = floor(hw / 2);
        CGFloat playNudge = [self isCurrentlyPlaying] ? 0.0 : 1.0;
        _playBtn.frame = NSMakeRect(cx - 20 + playNudge, 4, 40, 34);
        _back10Btn.frame = NSMakeRect(cx - 60, 7, 34, 28);
        _fwd10Btn.frame = NSMakeRect(cx + 26, 7, 34, 28);

        // Right cluster: Audio/Subtitles + Chromecast (when present) + AirPlay + Full Screen
        CGFloat rx = hw - 12;
        if (!_fsBtn.hidden) { rx -= 32; _fsBtn.frame = NSMakeRect(rx, 7, 32, 28); rx -= 4; }
        rx -= 30;
        _routePicker.frame = NSMakeRect(rx, 7, 28, 28);
        _airplayBtn.frame = NSMakeRect(rx - 2, 7, 32, 28);
        if (!_castBtn.hidden) {
            rx -= 34;
            _castBtn.frame = NSMakeRect(rx, 7, 32, 28);
        }
        rx -= 6;
        rx -= 32; _tracksBtn.frame = NSMakeRect(rx, 7, 32, 28);
    }

    if (!_subLabel.hidden) {
        CGFloat maxW = MIN(b.size.width - 80, 760);
        NSSize sz = [_subLabel sizeThatFits:NSMakeSize(maxW, 200)];
        CGFloat sw2 = MIN(maxW, sz.width + 20), sh2 = sz.height + 8;
        CGFloat subY = (_hud.alphaValue > 0.1) ? 106 : 36;
        _subLabel.frame = NSMakeRect(floor(NSMidX(b) - sw2 / 2), subY, sw2, sh2);
    }

    if (_centerBadgeLabel.stringValue.length) {
        NSSize bs = _centerBadgeLabel.fittingSize;
        CGFloat bw = bs.width + 28, bh = 32;
        CGFloat by = _holding2x ? (NSMaxY(b) - 56) : floor(NSMidY(b) - bh / 2);
        _centerBadge.frame = NSMakeRect(floor(NSMidX(b) - bw / 2), by, bw, bh);
        _centerBadgeLabel.frame = NSMakeRect(0, floor((bh - bs.height) / 2), bw, bs.height);
    }
}

- (NSString *)chapterTitleAtSeconds:(double)sec {
    NSString *title = nil;
    for (LPChapter *c in _chapters) {
        if (c.startSec <= sec + 0.25) title = c.title;
        else break;
    }
    return title;
}

- (void)handleScrubHoverAtSeconds:(double)sec xInScrubber:(CGFloat)xInScrubber visible:(BOOL)visible {
    if (!visible || [self durationSeconds] <= 0) {
        _previewCard.hidden = YES;
        return;
    }
    NSPoint hudPt = [_scrubber convertPoint:NSMakePoint(xInScrubber, NSMaxY(_scrubber.bounds)) toView:self];
    NSString *chap = [self chapterTitleAtSeconds:sec];
    [_previewCard updateTime:sec chapter:chap thumbnail:_audioOnly ? nil : _lastPreviewThumb];
    CGFloat pw = _previewCard.frame.size.width, ph = _previewCard.frame.size.height;
    CGFloat px = MAX(14, MIN(self.bounds.size.width - pw - 14, floor(hudPt.x - pw / 2)));
    CGFloat py = NSMaxY(_hud.frame) + 10;
    _previewCard.frame = NSMakeRect(px, py, pw, ph);
    _previewCard.hidden = NO;

    if (!_audioOnly && fabs(sec - _lastPreviewReqSec) >= 0.35) {
        _lastPreviewReqSec = sec;
        __weak LPVideoHostView *weakSelf = self;
        if (_avPreviewGen) {
            CMTime ct = CMTimeMakeWithSeconds(sec, 600);
            [_avPreviewGen cancelAllCGImageGeneration];
            [_avPreviewGen generateCGImagesAsynchronouslyForTimes:@[[NSValue valueWithCMTime:ct]]
                completionHandler:^(CMTime req, CGImageRef cg, CMTime act, AVAssetImageGeneratorResult res, NSError *err) {
                if (res == AVAssetImageGeneratorSucceeded && cg) {
                    NSImage *img = [[NSImage alloc] initWithCGImage:cg size:NSMakeSize(CGImageGetWidth(cg), CGImageGetHeight(cg))];
                    dispatch_async(dispatch_get_main_queue(), ^{
                        LPVideoHostView *s = weakSelf;
                        if (!s || s->_previewCard.hidden) return;
                        s->_lastPreviewThumb = img;
                        [s->_previewCard updateTime:sec chapter:chap thumbnail:img];
                        CGFloat nw = s->_previewCard.frame.size.width, nh = s->_previewCard.frame.size.height;
                        CGFloat nx = MAX(14, MIN(s.bounds.size.width - nw - 14, floor(hudPt.x - nw / 2)));
                        s->_previewCard.frame = NSMakeRect(nx, NSMaxY(s->_hud.frame) + 10, nw, nh);
                    });
                }
            }];
        } else if (_mkvPreviewGen) {
            [_mkvPreviewGen requestThumbnailAtSeconds:sec completion:^(NSImage *img) {
                LPVideoHostView *s = weakSelf;
                if (!s || s->_previewCard.hidden || !img) return;
                s->_lastPreviewThumb = img;
                [s->_previewCard updateTime:sec chapter:chap thumbnail:img];
                CGFloat nw = s->_previewCard.frame.size.width, nh = s->_previewCard.frame.size.height;
                CGFloat nx = MAX(14, MIN(s.bounds.size.width - nw - 14, floor(hudPt.x - nw / 2)));
                s->_previewCard.frame = NSMakeRect(nx, NSMaxY(s->_hud.frame) + 10, nw, nh);
            }];
        }
    }
}

- (void)syncNowPlayingInfo {
    if (_compactMode || activeMediaHost != self || !_path.length) return;
    MPNowPlayingInfoCenter *center = [MPNowPlayingInfoCenter defaultCenter];
    double dur = [self durationSeconds], cur = [self currentSeconds];
    BOOL playing = [self isCurrentlyPlaying];
    BOOL actuallyMoving = playing && ![self isBuffering];
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    NSString *title = _audioTitle.stringValue.length ? _audioTitle.stringValue
                    : (LPIsStreamURL(_path) ? _path : _path.lastPathComponent.stringByDeletingPathExtension);
    info[MPMediaItemPropertyTitle] = title;
    if (_audioOnly && _audioSub.stringValue.length) info[MPMediaItemPropertyArtist] = _audioSub.stringValue;
    if (dur > 0) info[MPMediaItemPropertyPlaybackDuration] = @(dur);
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(cur);
    info[MPNowPlayingInfoPropertyPlaybackRate] = @(actuallyMoving ? _speed : 0.0f);
    NSImage *art = _audioOnly ? _artView.image : _videoArtwork;
    if (art) {
        info[MPMediaItemPropertyArtwork] = [[MPMediaItemArtwork alloc] initWithBoundsSize:art.size requestHandler:^NSImage *(CGSize sz) { return art; }];
    }
    center.nowPlayingInfo = info;
    center.playbackState = playing ? MPNowPlayingPlaybackStatePlaying : MPNowPlayingPlaybackStatePaused;
}

- (NSInteger)currentVideoFpsMilli {
    if (_engine) return [_engine videoFpsMilli];
    if (_avPlayer.currentItem) {
        AVAssetTrack *vt = [_avPlayer.currentItem.asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        if (vt && vt.nominalFrameRate >= 10.0f) return (NSInteger)llround((double)vt.nominalFrameRate * 1000.0);
    }
    return 0;
}

- (void)captureVideoArtworkForPath:(NSString *)path asset:(AVAsset *)asset {
    if (_compactMode || _audioOnly || !path.length) return;
    uint64_t gen = _openGen;
    __weak LPVideoHostView *weakSelf = self;
    if (asset && !LPIsStreamURL(path)) {
        double dur = CMTimeGetSeconds(asset.duration);
        double atSec = (isfinite(dur) && dur > 8.0) ? MIN(6.0, dur * 0.1) : 0.5;
        AVAssetImageGenerator *g = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        g.appliesPreferredTrackTransform = YES;
        g.maximumSize = CGSizeMake(480, 270);
        g.requestedTimeToleranceBefore = CMTimeMake(2, 1);
        g.requestedTimeToleranceAfter = CMTimeMake(2, 1);
        [g generateCGImagesAsynchronouslyForTimes:@[[NSValue valueWithCMTime:CMTimeMakeWithSeconds(atSec, 600)]]
                                completionHandler:^(CMTime req, CGImageRef cg, CMTime act, AVAssetImageGeneratorResult res, NSError *err) {
            if (res == AVAssetImageGeneratorSucceeded && cg) {
                NSImage *img = [[NSImage alloc] initWithCGImage:cg size:NSMakeSize(CGImageGetWidth(cg), CGImageGetHeight(cg))];
                NSData *jpg = JPEGDataFromNSImage(img);
                dispatch_async(dispatch_get_main_queue(), ^{
                    LPVideoHostView *s = weakSelf;
                    if (!s || s->_openGen != gen || ![s->_path isEqual:path]) return;
                    s->_videoArtwork = img;
                    s->_videoArtworkJPEG = jpg;
                    [s syncNowPlayingInfo];
                });
            }
        }];
    } else if (_mkvPreviewGen) {
        double dur = _engine.duration;
        double atSec = (dur > 8.0) ? MIN(6.0, dur * 0.1) : 0.5;
        [_mkvPreviewGen requestThumbnailAtSeconds:atSec completion:^(NSImage *img) {
            LPVideoHostView *s = weakSelf;
            if (!s || !img || s->_openGen != gen || ![s->_path isEqual:path]) return;
            s->_videoArtwork = img;
            s->_videoArtworkJPEG = JPEGDataFromNSImage(img);
            [s syncNowPlayingInfo];
        }];
    }
}

- (void)applyPreferredLanguages {
    NSString *prefAud = [NSUserDefaults.standardUserDefaults stringForKey:LPS("preferredAudioLang")];
    NSString *prefSub = [NSUserDefaults.standardUserDefaults stringForKey:LPS("preferredSubLang")];
    BOOL prefSubsOn = [NSUserDefaults.standardUserDefaults boolForKey:LPS("preferredSubsOn")];
    if (_engine) {
        if (prefAud.length && _engine.audioTracks.count > 1) {
            for (LPMediaTrackInfo *a in _engine.audioTracks) {
                if ([a.language.lowercaseString hasPrefix:prefAud.lowercaseString]) {
                    [_engine selectAudioTrack:a.number];
                    break;
                }
            }
        }
        if (prefSubsOn && !_externalSubsEnabled && _engine.subtitleTracks.count) {
            for (LPMediaTrackInfo *st in _engine.subtitleTracks) {
                if (!prefSub.length || [st.language.lowercaseString hasPrefix:prefSub.lowercaseString]) {
                    [_engine selectSubtitleTrack:st.number];
                    break;
                }
            }
        }
    } else if (_avPlayer.currentItem) {
        AVAsset *asset = _avPlayer.currentItem.asset;
        if (prefAud.length) {
            AVMediaSelectionGroup *ag = [asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicAudible];
            for (AVMediaSelectionOption *o in ag.options) {
                if ([o.extendedLanguageTag.lowercaseString hasPrefix:prefAud.lowercaseString]) {
                    [_avPlayer.currentItem selectMediaOption:o inMediaSelectionGroup:ag];
                    break;
                }
            }
        }
        if (prefSubsOn && !_externalSubsEnabled) {
            AVMediaSelectionGroup *lg = [asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicLegible];
            for (AVMediaSelectionOption *o in lg.options) {
                if (!prefSub.length || [o.extendedLanguageTag.lowercaseString hasPrefix:prefSub.lowercaseString]) {
                    [_avPlayer.currentItem selectMediaOption:o inMediaSelectionGroup:lg];
                    break;
                }
            }
        }
    }
}

- (void)setupAudioCardForPath:(NSString *)path asset:(AVAsset *)asset {
    _audioCard.hidden = NO;
    NSString *title = LPIsStreamURL(path) ? path : path.lastPathComponent.stringByDeletingPathExtension;
    NSString *artist = @"", *album = @"";
    NSImage *art = nil;
    if (asset) {
        for (AVMetadataItem *it in asset.commonMetadata) {
            if ([it.commonKey isEqualToString:AVMetadataCommonKeyTitle] && it.stringValue.length) title = it.stringValue;
            else if ([it.commonKey isEqualToString:AVMetadataCommonKeyArtist] && it.stringValue.length) artist = it.stringValue;
            else if ([it.commonKey isEqualToString:AVMetadataCommonKeyAlbumName] && it.stringValue.length) album = it.stringValue;
            else if ([it.commonKey isEqualToString:AVMetadataCommonKeyArtwork] && it.dataValue.length) art = [[NSImage alloc] initWithData:it.dataValue];
        }
    }
    if (!art) art = ExtractFLACCoverArt(path);
    _artView.image = art ?: RenderAudioGlyphImage(path.pathExtension);
    _audioTitle.stringValue = title;
    if (artist.length && album.length) _audioSub.stringValue = [NSString stringWithFormat:@"%@  ·  %@", artist, album];
    else _audioSub.stringValue = artist.length ? artist : (album.length ? album : LPS("Audio"));
    _audioMeta.stringValue = _engine.audioSummary ?: FormatAudioAssetMeta(path, asset);

    if (art) {
        uint64_t gen = _openGen;
        __weak LPVideoHostView *weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            NSImage *bg = RenderAmbientArtworkBackdrop(art);
            if (!bg) return;
            dispatch_async(dispatch_get_main_queue(), ^{
                LPVideoHostView *s = weakSelf;
                if (!s || s->_openGen != gen || !s->_audioOnly) return;
                s->_ambientBg.image = bg;
                s->_ambientBg.hidden = NO;
                s->_ambientBg.alphaValue = 0.0;
                [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
                    ctx.duration = 0.35;
                    s->_ambientBg.animator.alphaValue = 0.34;
                } completionHandler:nil];
            });
        });
    } else {
        _ambientBg.image = nil;
        _ambientBg.hidden = YES;
    }

    if (!_compactMode && !LPIsStreamURL(path)) {
        uint64_t gen = _openGen;
        BOOL demux = LPIsDemuxedPath(path);
        __weak LPVideoHostView *weakSelf = self;
        ComputeAudioWaveformAsync(path, demux, ^(NSData *peaks) {
            LPVideoHostView *s = weakSelf;
            if (!s || s->_openGen != gen || !s->_audioOnly) return;
            s->_scrubber.waveform = peaks;
            s->_scrubber.needsDisplay = YES;
        });
    }
    self.needsLayout = YES;
}

- (void)attachBoostMixToItem:(AVPlayerItem *)item {
    if (!item || _volume <= 1.01f || [self isAirPlayCasting]) return;
    AVAssetTrack *audTrack = [item.asset tracksWithMediaType:AVMediaTypeAudio].firstObject;
    if (!audTrack) return;
    LPBoostCtx *ctx = calloc(1, sizeof(LPBoostCtx));
    atomic_store(&ctx->gain, MAX(1.0f, _volume));
    MTAudioProcessingTapCallbacks cb = {
        .version = kMTAudioProcessingTapCallbacksVersion_0,
        .clientInfo = ctx,
        .init = BoostTapInit,
        .finalize = BoostTapFinalize,
        .prepare = NULL,
        .unprepare = NULL,
        .process = BoostTapProcess,
    };
    MTAudioProcessingTapRef tap = NULL;
    if (MTAudioProcessingTapCreate(kCFAllocatorDefault, &cb, kMTAudioProcessingTapCreationFlag_PreEffects, &tap) == noErr && tap) {
        AVMutableAudioMixInputParameters *params = [AVMutableAudioMixInputParameters audioMixInputParametersWithTrack:audTrack];
        params.audioTapProcessor = tap;
        AVMutableAudioMix *mix = [AVMutableAudioMix audioMix];
        mix.inputParameters = @[params];
        item.audioMix = mix;
        _boostCtx = ctx;
        CFRelease(tap);
    } else {
        free(ctx);
    }
}

- (void)detachObservers {
    if (_avStallObs) { [NSNotificationCenter.defaultCenter removeObserver:_avStallObs]; _avStallObs = nil; }
    if (_avFailObs) { [NSNotificationCenter.defaultCenter removeObserver:_avFailObs]; _avFailObs = nil; }
    if (_observedItem) {
        [_observedItem removeObserver:self forKeyPath:LPS("status") context:LPKVOItemCtx];
        _observedItem = nil;
    }
    if (_observedPlayer) {
        [_observedPlayer removeObserver:self forKeyPath:LPS("timeControlStatus") context:LPKVOPlayerCtx];
        [_observedPlayer removeObserver:self forKeyPath:LPS("externalPlaybackActive") context:LPKVOPlayerCtx];
        _observedPlayer = nil;
    }
}

- (void)attachObserversToPlayer:(AVPlayer *)p item:(AVPlayerItem *)item {
    [self detachObservers];
    if (p) {
        [p addObserver:self forKeyPath:LPS("timeControlStatus") options:NSKeyValueObservingOptionNew context:LPKVOPlayerCtx];
        [p addObserver:self forKeyPath:LPS("externalPlaybackActive") options:NSKeyValueObservingOptionNew context:LPKVOPlayerCtx];
        _observedPlayer = p;
    }
    if (item) {
        [item addObserver:self forKeyPath:LPS("status") options:NSKeyValueObservingOptionNew context:LPKVOItemCtx];
        _observedItem = item;
        __weak LPVideoHostView *weakSelf = self;
        _avStallObs = [NSNotificationCenter.defaultCenter addObserverForName:AVPlayerItemPlaybackStalledNotification
                                                                       object:item queue:NSOperationQueue.mainQueue
                                                                   usingBlock:^(NSNotification *n) {
            LPVideoHostView *s = weakSelf;
            if (!s || !s->_avPlayer || !s->_wantsPlay) return;
            if ([s isAirPlayCasting] || s->_hlsServer) {
                // Gently resume without seeking backward (seeking causes TV stutter!).
                [s->_avPlayer play];
                if (fabsf(s->_speed - 1.0f) > 0.01f) s->_avPlayer.rate = s->_speed;
            }
        }];
        _avFailObs = [NSNotificationCenter.defaultCenter addObserverForName:AVPlayerItemFailedToPlayToEndTimeNotification
                                                                     object:item queue:NSOperationQueue.mainQueue
                                                                 usingBlock:^(NSNotification *n) {
            LPVideoHostView *s = weakSelf;
            if (!s || !s->_hlsServer || s->_photoCasting || s->_tvRecoveryAttempts >= 2) return;
            s->_tvRecoveryAttempts++;
            [s restartAirPlayStream:nil];
        }];
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)context {
    if (context != LPKVOPlayerCtx && context != LPKVOItemCtx) {
        [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
        return;
    }
    __weak LPVideoHostView *weakSelf = self;
    void (^handle)(void) = ^{
        LPVideoHostView *s = weakSelf;
        if (!s) return;
        if (context == LPKVOItemCtx && object == s->_observedItem) {
            AVPlayerItemStatus st = s->_observedItem.status;
            if (st == AVPlayerItemStatusReadyToPlay) {
                BOOL openPickerNow = s->_pendingOpenRoutePicker;
                s->_pendingOpenRoutePicker = NO;
                [s applyPreferredLanguages];
                if (s->_pendingInitialSeekSec >= 0.0) {
                    double seekSec = s->_pendingInitialSeekSec;
                    BOOL wantPlay = s->_pendingInitialPlay;
                    s->_pendingInitialSeekSec = -1.0;
                    s->_pendingInitialPlay = NO;
                    AVPlayer *pl = s->_avPlayer;
                    if (seekSec > 0.25 && pl) {
                        [pl seekToTime:CMTimeMakeWithSeconds(seekSec, 600)
                       toleranceBefore:CMTimeMake(1, 2) toleranceAfter:CMTimeMake(1, 2)
                     completionHandler:^(BOOL finished) {
                            dispatch_async(dispatch_get_main_queue(), ^{
                                if (s && s->_avPlayer == pl) {
                                    if (wantPlay && !openPickerNow) {
                                        s->_wantsPlay = YES;
                                        [pl play];
                                        if (fabsf(s->_speed - 1.0f) > 0.01f) pl.rate = s->_speed;
                                    }
                                    [s updateUI];
                                    if (openPickerNow) [s openRoutePickerPopover];
                                }
                            });
                        }];
                    } else if (pl) {
                        if (wantPlay && !openPickerNow) {
                            s->_wantsPlay = YES;
                            [pl play];
                            if (fabsf(s->_speed - 1.0f) > 0.01f) pl.rate = s->_speed;
                        }
                        if (openPickerNow) [s openRoutePickerPopover];
                    }
                } else if (openPickerNow) {
                    [s openRoutePickerPopover];
                }
                [s updateUI];
                [s updateAirPlayCard];
            } else if (st == AVPlayerItemStatusFailed) {
                s->_pendingInitialSeekSec = -1.0;
                s->_pendingInitialPlay = NO;
                s->_pendingOpenRoutePicker = NO;
                NSString *msg = s->_observedItem.error.localizedDescription ?: LPS("Playback failed");
                LPToastOnHost([s ownerHost], msg);
                [s updateAirPlayCard];
            }
        } else if (context == LPKVOPlayerCtx && object == s->_observedPlayer) {
            if ([keyPath isEqualToString:LPS("externalPlaybackActive")]) {
                BOOL casting = [s isAirPlayCasting];
                if (casting) {
                    if (s->_avPlayer.currentItem.audioMix) {
                        s->_avPlayer.currentItem.audioMix = nil;
                        s->_boostCtx = NULL;
                    }
                    s->_tvStallSince = 0;
                    s->_tvRecoveryAttempts = 0;
                    s->_tvLastSec = [s currentSeconds];
                    if (s->_photoCasting) {
                        [s->_avPlayer pause];
                    }
                }
                [s setSleepPrevented:[s isCurrentlyPlaying] || (casting && s->_photoCasting)];
                [s updateAirPlayCard];
                [s updateUI];
                LPUpdateToolbarForContext([s ownerHost]);
            } else if ([keyPath isEqualToString:LPS("timeControlStatus")]) {
                AVPlayerTimeControlStatus st = s->_avPlayer.timeControlStatus;
                if (st == AVPlayerTimeControlStatusPlaying) {
                    s->_wantsPlay = YES;
                    s->_tvStallSince = 0;
                    s->_tvRecoveryAttempts = 0;
                } else if (st == AVPlayerTimeControlStatusPaused && s->_avPlayer.rate == 0.0f &&
                           s->_pendingInitialSeekSec < 0 && !s->_pendingOpenRoutePicker) {
                    s->_wantsPlay = NO;
                    s->_tvStallSince = 0;
                }
                [s updateAirPlayCard];
                [s updateUI];
                [s syncNowPlayingInfo];
            }
        }
    };
    if (NSThread.isMainThread) handle();
    else dispatch_async(dispatch_get_main_queue(), handle);
}

#pragma mark - AVRoutePickerViewDelegate (Clean AirPlay Handoff)

- (void)routePickerViewWillBeginPresentingRoutes:(AVRoutePickerView *)routePickerView {
    // Never pause AVPlayer while the picker is open — macOS negotiates AirPlay Video immediately
    // when the user clicks a TV, whereas pausing causes macOS to connect AirPlay Audio only!
    _wasPlayingBeforeRoutePicker = _wantsPlay || [self isCurrentlyPlaying];
}

- (void)routePickerViewDidEndPresentingRoutes:(AVRoutePickerView *)routePickerView {
    __weak LPVideoHostView *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.20 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        LPVideoHostView *s = weakSelf;
        if (!s || !s->_avPlayer) return;
        if (s->_photoCasting) {
            [s->_avPlayer play];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (s && s->_photoCasting && s->_avPlayer) [s->_avPlayer pause];
            });
            return;
        }
        if (s->_avPlayer.currentItem.status == AVPlayerItemStatusFailed && s->_hlsServer) {
            [s resetAirPlayConnection:nil];
            return;
        }
        if (s->_wasPlayingBeforeRoutePicker || s->_wantsPlay || [s isAirPlayCasting]) {
            s->_wantsPlay = YES;
            if (s->_avPlayer.rate == 0.0f) {
                [s->_avPlayer play];
                if (fabsf(s->_speed - 1.0f) > 0.01f) s->_avPlayer.rate = s->_speed;
            }
            [s updateUI];
        }
    });
}

- (BOOL)hasActiveAVLegibleTrack {
    if (!_avPlayer.currentItem) return NO;
    AVMediaSelectionGroup *g = [_avPlayer.currentItem.asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicLegible];
    if (!g) return NO;
    return [_avPlayer.currentItem.currentMediaSelection selectedMediaOptionInMediaSelectionGroup:g] != nil;
}

- (NSString *)activeSubtitleDisplayName {
    if ([self isChromecastCasting]) {
        NSArray<NSNumber *> *aids = _castSession.activeTrackIDs;
        if (aids.count) {
            NSInteger tid = aids.firstObject.integerValue;
            for (NSDictionary *tr in _castTracks) {
                if ([tr[LPS("trackId")] integerValue] == tid) return tr[LPS("name")];
            }
        }
        return nil;
    }
    if (_avPlayer.currentItem) {
        AVMediaSelectionGroup *g = [_avPlayer.currentItem.asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicLegible];
        if (g) {
            AVMediaSelectionOption *opt = [_avPlayer.currentItem.currentMediaSelection selectedMediaOptionInMediaSelectionGroup:g];
            if (opt) return opt.displayName;
        }
    }
    if (_externalSubsEnabled && _externalSubs.count) return _externalSubName.length ? _externalSubName : LPS("External");
    if (_engine && _engine.activeSubtitleTrack) return [_engine trackWithNumber:_engine.activeSubtitleTrack].displayLabel;
    return nil;
}

- (void)updateAirPlayCard {
    BOOL gcast = [self isChromecastCasting] && !_castPhotoMode;
    BOOL air = [self isAirPlayCasting] && !_audioOnly;
    if (!gcast && !air) {
        if (!_airplayCard.hidden) {
            _airplayCard.hidden = YES;
            _airplayRetryBtn.hidden = YES;
            self.needsLayout = YES;
        }
        return;
    }
    if (gcast) {
        NSString *devName = _castSession.device.name.length ? _castSession.device.name : LPS("Chromecast");
        _airplayIcon.image = LPCastGlyphImage(YES);
        _airplayTitle.stringValue = _audioOnly && _audioTitle.stringValue.length
            ? _audioTitle.stringValue
            : (_path.length ? _path.lastPathComponent.stringByDeletingPathExtension : LPS("Media"));
        BOOL waiting = _castSession.isBuffering || !_castSession.isReadyForMedia;
        BOOL playing = _castSession.isPlaying;
        NSString *base = waiting ? LPFmt("Buffering on %@…", devName)
                       : (playing ? LPFmt("Playing on %@", devName) : LPFmt("Paused on %@", devName));
        NSString *sub = [self activeSubtitleDisplayName];
        _airplayStatus.stringValue = sub.length ? LPFmt("%@  ·  CC: %@", base, sub) : base;
        _airplayStatus.textColor = waiting ? [NSColor colorWithRed:1.0 green:0.78 blue:0.35 alpha:0.95]
                                           : [NSColor colorWithWhite:1 alpha:0.78];
        BOOL layoutChanged = (_airplayCard.hidden || !_airplayRetryBtn.hidden);
        _airplayCard.hidden = NO;
        _airplayRetryBtn.hidden = YES;
        if (layoutChanged) self.needsLayout = YES;
        return;
    }
    _airplayIcon.image = [LPSymbol(LPS("airplayvideo")) imageWithSymbolConfiguration:
                          [NSImageSymbolConfiguration configurationWithPointSize:40 weight:NSFontWeightLight]];
    _airplayTitle.stringValue = _path.length ? _path.lastPathComponent.stringByDeletingPathExtension : LPS("Video");
    BOOL waiting = [self isBuffering];
    BOOL playing = (_avPlayer.timeControlStatus == AVPlayerTimeControlStatusPlaying);
    NSString *base = waiting ? LPS("Buffering on TV…") : (playing ? LPS("Playing on TV") : LPS("Paused on TV"));
    NSString *sub = [self activeSubtitleDisplayName];
    _airplayStatus.stringValue = sub.length ? LPFmt("%@  ·  CC: %@", base, sub) : base;
    _airplayStatus.textColor = waiting ? [NSColor colorWithRed:1.0 green:0.78 blue:0.35 alpha:0.95]
                                       : [NSColor colorWithWhite:1 alpha:0.78];
    BOOL showRetry = (_hlsServer != nil && waiting && _tvStallSince > 0 && (CFAbsoluteTimeGetCurrent() - _tvStallSince) >= 3.5);
    BOOL layoutChanged = (_airplayCard.hidden || _airplayRetryBtn.hidden != !showRetry);
    _airplayCard.hidden = NO;
    _airplayRetryBtn.hidden = !showRetry;
    if (layoutChanged) self.needsLayout = YES;
}

- (void)resetAirPlayConnection:(id)sender {
    if (_audioOnly || !_path.length) return;
    double cur = [self currentSeconds];
    BOOL wasPlaying = _wantsPlay || [self isCurrentlyPlaying];
    // Tear down any wedged AVPlayer routing context cleanly (so you never have to quit Redroom!)
    LPHlsServer *oldSrv = _hlsServer;
    _hlsServer = nil;
    if (_avPlayer) _avPlayer.allowsExternalPlayback = NO;
    [self teardownPlayers];
    StopHlsServerGracefully(oldSrv);
    _pendingInitialSeekSec = cur;
    _wantsPlay = wasPlaying;
    LPToastCOnHost([self ownerHost], "Reconnecting AirPlay…");
    if (LPIsDemuxedPath(_path) || (_externalSubsEnabled && _externalSubs.count > 0 && !LPIsPhotoURI(_path) && !LPIsStreamURL(_path))) {
        [self startHlsStreamAndOpenPicker:YES];
    } else {
        // Native MP4/MOV: recreate fresh AVPlayer cleanly at exact timestamp and open route picker
        _avPlayer = [AVPlayer new];
        _avPlayer.allowsExternalPlayback = YES;
        _avPlayer.muted = _muted;
        _avPlayer.volume = MIN(1.0f, _volume);
        _routePicker.player = _avPlayer;
        _avLayer = [AVPlayerLayer playerLayerWithPlayer:_avPlayer];
        _avLayer.frame = _videoSurface.bounds;
        _avLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        [_videoSurface.layer addSublayer:_avLayer];
        if (AVPictureInPictureController.isPictureInPictureSupported) {
            _pip = [[AVPictureInPictureController alloc] initWithPlayerLayer:_avLayer];
            _pip.delegate = self;
        }
        NSURL *u = LPIsStreamURL(_path) ? [NSURL URLWithString:_path] : [NSURL fileURLWithPath:_path];
        [self swapHlsItemURL:u seekTo:cur wantPlay:wasPlaying openPickerOnReady:YES];
        [self applyLayerTransform];
    }
}

- (void)stopAirPlayCasting:(id)sender {
    if ([self isChromecastCasting]) {
        [self stopChromecastCasting];
        return;
    }
    if (!_avPlayer) return;
    _avPlayer.allowsExternalPlayback = NO;
    [self updateAirPlayCard];
    LPUpdateToolbarForContext([self ownerHost]);
    LPToastCOnHost([self ownerHost], "Switched playback back to Mac");
    __weak LPVideoHostView *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        LPVideoHostView *s = weakSelf;
        if (s && s->_avPlayer) s->_avPlayer.allowsExternalPlayback = YES;
    });
}

#pragma mark - Comprehensive Google Cast (Chromecast / Google TV)

static NSString *CastMimeTypeForPath(NSString *path, BOOL *outUseHls) {
    NSString *ext = path.pathExtension.lowercaseString;
    if (outUseHls) *outUseHls = NO;
    if ([ext isEqualToString:LPS("webm")]) return LPS("video/webm");
    if ([ext isEqualToString:LPS("mp4")] || [ext isEqualToString:LPS("m4v")]) return LPS("video/mp4");
    if ([ext isEqualToString:LPS("mp3")]) return LPS("audio/mpeg");
    if ([ext isEqualToString:LPS("m4a")] || [ext isEqualToString:LPS("aac")]) return LPS("audio/mp4");
    if ([ext isEqualToString:LPS("flac")]) return LPS("audio/flac");
    if ([ext isEqualToString:LPS("wav")]) return LPS("audio/wav");
    if ([ext isEqualToString:LPS("ogg")] || [ext isEqualToString:LPS("opus")] || [ext isEqualToString:LPS("oga")]) return LPS("audio/ogg");
    if (outUseHls) *outUseHls = YES;
    return LPS("application/x-mpegurl");
}

- (void)hitChromecastBtn:(id)sender {
    [self presentChromecastPickerFromView:sender];
}

- (void)presentChromecastPickerFromView:(NSView *)anchor {
    [[LPCastManager shared] startDiscovery];
    NSArray<LPCastDevice *> *devs = [[LPCastManager shared] devices];
    NSMenu *menu = [NSMenu new];
    NSMenuItem *hdr = [[NSMenuItem alloc] initWithTitle:LPS("Chromecast / Google TV") action:NULL keyEquivalent:LPS("")];
    hdr.enabled = NO;
    [menu addItem:hdr];

    if (devs.count == 0) {
        NSMenuItem *none = [[NSMenuItem alloc] initWithTitle:LPS("Searching for Chromecast devices…") action:NULL keyEquivalent:LPS("")];
        none.enabled = NO;
        [menu addItem:none];
        NSMenuItem *ref = [[NSMenuItem alloc] initWithTitle:LPS("Refresh Devices") action:@selector(hitRefreshCastDevices:) keyEquivalent:LPS("")];
        ref.target = self;
        [menu addItem:ref];
    } else {
        for (LPCastDevice *d in devs) {
            if (!d.supportsVideo && !_audioOnly && self.playingVideo) continue;
            NSString *title = d.model.length && ![d.model isEqualToString:d.name]
                ? LPFmt("%@  (%@)", d.name, d.model) : d.name;
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:title action:@selector(pickChromecastDevice:) keyEquivalent:LPS("")];
            it.target = self;
            it.representedObject = d;
            it.image = LPSymbol(d.supportsVideo ? LPS("tv") : LPS("hifispeaker"));
            if ([self isChromecastCasting] && [_castSession.device.deviceID isEqualToString:d.deviceID]) {
                it.state = NSControlStateValueOn;
            }
            [menu addItem:it];
        }
    }
    if ([self isChromecastCasting]) {
        [menu addItem:NSMenuItem.separatorItem];
        NSMenuItem *disc = [[NSMenuItem alloc] initWithTitle:LPS("Stop Casting (Play on Mac)") action:@selector(hitStopChromecast:) keyEquivalent:LPS("")];
        disc.target = self;
        disc.image = LPSymbol(LPS("laptopcomputer"));
        [menu addItem:disc];
    }
    NSView *v = anchor ?: self;
    NSPoint loc = [v isKindOfClass:LPHudButton.class] ? NSMakePoint(0, v.bounds.size.height + 6) : NSMakePoint(0, 0);
    [menu popUpMenuPositioningItem:nil atLocation:loc inView:v];
}

- (void)hitRefreshCastDevices:(id)sender {
    [[LPCastManager shared] stopDiscovery];
    [[LPCastManager shared] startDiscovery];
    LPToastCOnHost([self ownerHost], "Searching for Chromecast / Google TV…");
}

- (void)hitStopChromecast:(id)sender { [self stopChromecastCasting]; }

- (void)pickChromecastDevice:(NSMenuItem *)item {
    LPCastDevice *dev = item.representedObject;
    if (![dev isKindOfClass:LPCastDevice.class]) return;
    if ([self isChromecastCasting] && [_castSession.device.deviceID isEqualToString:dev.deviceID]) {
        [self stopChromecastCasting];
        return;
    }
    LPHost *owner = [self ownerHost];
    if (self.playingVideo && _path.length) {
        [self startChromecastToDevice:dev];
    } else if (owner.pane.canvas.photo.image) {
        [self castPhotoToChromecast:owner.pane.canvas.photo.image path:owner.current device:dev];
    }
}

- (void)wireCastSessionCallbacks:(LPCastSession *)sess {
    __weak LPVideoHostView *weakSelf = self;
    sess.onStatusUpdate = ^{
        LPVideoHostView *s = weakSelf;
        if (!s || s->_castSession != sess) return;
        [s updateAirPlayCard];
        [s updateUI];
        [s syncNowPlayingInfo];
        LPUpdateToolbarForContext([s ownerHost]);
    };
    sess.onMediaFinished = ^{
        LPVideoHostView *s = weakSelf;
        if (!s || s->_castSession != sess || s->_castPhotoMode) return;
        [s handlePlaybackEnded];
    };
    sess.onError = ^(NSString *msg) {
        LPVideoHostView *s = weakSelf;
        if (!s || s->_castSession != sess) return;
        LPToastOnHost([s ownerHost], msg ?: LPS("Chromecast error"));
    };
    sess.onDisconnect = ^(NSString *reason) {
        LPVideoHostView *s = weakSelf;
        if (!s || s->_castSession != sess) return;
        s->_castSession = nil;
        LPHlsServer *old = s->_castServer;
        s->_castServer = nil;
        StopHlsServerGracefully(old);
        s->_castTracks = nil;
        s->_castPhotoMode = NO;
        [s updateAirPlayCard];
        [s updateUI];
        s.needsLayout = YES;
        LPUpdateToolbarForContext([s ownerHost]);
        if (reason.length) LPToastOnHost([s ownerHost], reason);
    };
}

- (void)startChromecastToDevice:(LPCastDevice *)device {
    if (!device || !_path.length || _castPreparing) return;
    _castPreparing = YES;
    uint64_t gen = ++_airplayGen;
    NSString *srcPath = _path;
    BOOL isAudio = _audioOnly;
    BOOL isStream = LPIsStreamURL(srcPath);
    double cur = (_pendingInitialSeekSec >= 0.0) ? _pendingInitialSeekSec : [self currentSeconds];
    double knownDur = [self durationSeconds];
    BOOL wasPlaying = _wantsPlay || [self isCurrentlyPlaying];
    float curRate = _speed;
    uint64_t prefAudio = _engine ? _engine.activeAudioTrack : _savedAudioTrack;
    uint64_t activeSub = _engine ? _engine.activeSubtitleTrack : _savedSubTrack;
    _savedAudioTrack = prefAudio;
    _savedSubTrack = activeSub;
    NSArray<LPSubCue *> *extSubs = _externalSubs;
    NSString *extName = _externalSubName;
    NSString *extLang = _externalSubLang;
    BOOL extEnabled = _externalSubsEnabled;
    double subDelay = _subDelaySec;
    NSArray<LPChapter *> *chaps = _chapters;
    NSData *artJpg = isAudio ? JPEGDataFromNSImage(_artView.image) : _videoArtworkJPEG;
    NSString *title = (isAudio && _audioTitle.stringValue.length) ? _audioTitle.stringValue
                    : (isStream ? srcPath : srcPath.lastPathComponent.stringByDeletingPathExtension);
    NSString *subtitle = isAudio ? _audioSub.stringValue : nil;

    // Pause local player immediately while TV connects
    if (_engine) [_engine pause];
    if (_avPlayer) { _avPlayer.allowsExternalPlayback = NO; [_avPlayer pause]; }

    BOOL reuseSess = (_castSession != nil && _castSession.isConnected &&
                      [_castSession.device.deviceID isEqualToString:device.deviceID]);
    if (!reuseSess) {
        [_castSession disconnectAndStopApp:NO];
        _castSession = [LPCastSession new];
        [self wireCastSessionCallbacks:_castSession];
        [_castSession connectToDevice:device];
    }
    _castPhotoMode = NO;
    _castKnownDuration = knownDur;
    _pendingInitialSeekSec = -1.0;
    LPToastOnHost([self ownerHost], LPFmt("Casting to %@…", device.name));
    [self updateAirPlayCard];
    self.needsLayout = YES;

    if (isStream) {
        _castPreparing = NO;
        NSURL *u = [NSURL URLWithString:srcPath];
        BOOL hls = [srcPath.lowercaseString containsString:LPS(".m3u8")];
        [_castSession loadMediaURL:u contentType:hls ? LPS("application/x-mpegurl") : LPS("video/mp4")
                             isHls:hls isPhoto:NO isAudio:isAudio title:title subtitle:subtitle
                        artworkURL:nil duration:knownDur startTime:cur autoplay:wasPlaying
                      playbackRate:curRate tracks:nil activeTrackIDs:nil];
        return;
    }

    __weak LPVideoHostView *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL useHls = NO;
        NSString *mime = CastMimeTypeForPath(srcPath, &useHls);
        // For MP4/M4V files, check if audio is AC-3/E-AC-3/ALAC/PCM (rejected by Google TV Chrome MSE);
        // if so, route through HLS with lossless video passthrough + on-the-fly AAC-LC audio transcode!
        if (!useHls && !isAudio && [mime isEqualToString:LPS("video/mp4")]) {
            AVURLAsset *probe = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:srcPath] options:nil];
            AVAssetTrack *at = [probe tracksWithMediaType:AVMediaTypeAudio].firstObject;
            if (at) {
                CMFormatDescriptionRef af = (__bridge CMFormatDescriptionRef)at.formatDescriptions.firstObject;
                if (af) {
                    FourCharCode asub = CMFormatDescriptionGetMediaSubType(af);
                    if (asub != kAudioFormatMPEG4AAC && asub != kAudioFormatMPEGLayer3) {
                        useHls = YES;
                        mime = LPS("application/x-mpegurl");
                    }
                }
            }
        }
        LPHlsServer *srv = [LPHlsServer new];
        BOOL ok = NO;
        if (useHls && !isAudio) {
            ok = [srv startWithPath:srcPath
                preferredAudioTrack:prefAudio
                     activeSubTrack:activeSub
                       externalSubs:extSubs
                    externalSubName:extName
                    externalSubLang:extLang
                externalSubsEnabled:extEnabled
                        subDelaySec:subDelay
                         initialSec:cur
                           chapters:chaps
                        artworkJPEG:artJpg
                      forChromecast:YES];
            // Fallback for VP8/VP9/AV1 MKVs: Google TV decodes WebM-compatible codecs natively as video/webm!
            if (!ok && [srcPath.pathExtension.lowercaseString isEqualToString:LPS("mkv")]) {
                [srv stop];
                srv = [LPHlsServer new];
                ok = [srv startDirectFileWithPath:srcPath
                                         mimeType:LPS("video/webm")
                                     externalSubs:extSubs
                                  externalSubName:extName
                                  externalSubLang:extLang
                              externalSubsEnabled:extEnabled
                                      subDelaySec:subDelay
                                      artworkJPEG:artJpg];
            }
        } else {
            ok = [srv startDirectFileWithPath:srcPath
                                     mimeType:mime
                                 externalSubs:extSubs
                              externalSubName:extName
                              externalSubLang:extLang
                          externalSubsEnabled:extEnabled
                                  subDelaySec:subDelay
                                  artworkJPEG:artJpg];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            LPVideoHostView *s = weakSelf;
            if (!s || s->_airplayGen != gen || ![s->_path isEqual:srcPath] || !s->_castSession) {
                if (s) s->_castPreparing = NO;
                [srv stop];
                return;
            }
            s->_castPreparing = NO;
            if (!ok || !srv.mediaURL) {
                [srv stop];
                LPToastOnHost([s ownerHost], srv.rejectReason ?: LPS("Couldn’t stream this format to Chromecast"));
                return;
            }
            if (srv.isLocalhostOnly) {
                LPToastCOnHost([s ownerHost], "Connect Mac to Wi-Fi or Ethernet to Cast");
            }
            // Release local AVPlayer/LPMediaEngine decode resources while TV plays
            LPCastSession *keptCast = s->_castSession;
            LPHlsServer *oldCastSrv = s->_castServer;
            s->_castSession = nil;
            s->_castServer = nil;
            [s teardownPlayers];
            s->_castSession = keptCast;
            s->_castServer = srv;
            StopHlsServerGracefully(oldCastSrv);

            NSArray<NSDictionary *> *tracks = [srv castSubtitleTracks];
            NSArray<NSNumber *> *activeIDs = [srv defaultCastSubtitleTrackIDs];
            s->_castTracks = tracks;
            s->_wantsPlay = wasPlaying;
            [keptCast loadMediaURL:srv.mediaURL
                       contentType:srv.mediaContentType
                             isHls:srv.isHlsMode
                           isPhoto:NO
                           isAudio:isAudio
                             title:title
                          subtitle:subtitle
                        artworkURL:srv.artworkURL
                          duration:knownDur
                         startTime:cur
                          autoplay:wasPlaying
                      playbackRate:curRate
                            tracks:tracks
                    activeTrackIDs:activeIDs];
            [s setSleepPrevented:YES];
            [s updateAirPlayCard];
            [s updateUI];
            s.needsLayout = YES;
            LPUpdateToolbarForContext([s ownerHost]);
        });
    });
}

- (void)castPhotoToChromecast:(NSImage *)image path:(NSString *)path device:(id)deviceObj {
    if (!image) return;
    LPCastDevice *dev = [deviceObj isKindOfClass:LPCastDevice.class] ? (LPCastDevice *)deviceObj : _castSession.device;
    if (!dev) return;
    NSData *jpeg = JPEGDataFromNSImage(image);
    if (!jpeg.length) return;

    _castPhotoMode = YES;
    _photoCasting = NO;
    _audioOnly = NO;
    _path = path;
    NSString *title = path.length ? path.lastPathComponent.stringByDeletingPathExtension : LPS("Photo");

    BOOL reuseSess = (_castSession != nil && _castSession.isConnected &&
                      [_castSession.device.deviceID isEqualToString:dev.deviceID]);
    if (!reuseSess) {
        [_castSession disconnectAndStopApp:NO];
        _castSession = [LPCastSession new];
        [self wireCastSessionCallbacks:_castSession];
        [_castSession connectToDevice:dev];
        LPToastOnHost([self ownerHost], LPFmt("Casting photos to %@…", dev.name));
    }

    NSURL *url = nil;
    if (_castServer && _castServer.isPhotoMode && !_castServer.isHlsMode) {
        url = [_castServer updateCastPhotoJPEG:jpeg title:title];
    } else {
        LPHlsServer *srv = [LPHlsServer new];
        if ([srv startCastPhotoJPEG:jpeg title:title]) {
            LPHlsServer *old = _castServer;
            _castServer = srv;
            StopHlsServerGracefully(old);
            url = srv.mediaURL;
        }
    }
    if (!url) return;
    [_castSession loadMediaURL:url contentType:LPS("image/jpeg") isHls:NO isPhoto:YES isAudio:NO
                         title:title subtitle:nil artworkURL:nil duration:0 startTime:0
                      autoplay:YES playbackRate:1.0f tracks:nil activeTrackIDs:nil];
    LPUpdateToolbarForContext([self ownerHost]);
}

- (void)stopChromecastCasting {
    if (!_castSession && !_castServer) return;
    double cur = _castSession ? _castSession.currentTime : 0.0;
    BOOL wasPhoto = _castPhotoMode;
    NSString *resumePath = _path;
    LPCastSession *oldSess = _castSession;
    LPHlsServer *oldSrv = _castServer;
    _castSession = nil;
    _castServer = nil;
    _castTracks = nil;
    _castPhotoMode = NO;
    _castPreparing = NO;
    [oldSess disconnectAndStopApp:YES];
    StopHlsServerGracefully(oldSrv);
    [self updateAirPlayCard];
    self.needsLayout = YES;
    LPUpdateToolbarForContext([self ownerHost]);

    if (!wasPhoto && resumePath.length && !self.hidden) {
        LPToastCOnHost([self ownerHost], "Switched playback back to Mac");
        [self openPath:resumePath];
        if (cur > 1.0) [self seekTo:cur];
    } else if (wasPhoto) {
        LPToastCOnHost([self ownerHost], "Stopped casting to Chromecast");
    }
}

- (void)swapHlsItemURL:(NSURL *)url seekTo:(double)sec wantPlay:(BOOL)wantPlay openPickerOnReady:(BOOL)openPicker {
    if (!_avPlayer || !url) return;
    AVPlayerItem *item = [AVPlayerItem playerItemWithURL:url];
    _pendingInitialSeekSec = sec;
    _pendingInitialPlay = wantPlay;
    _pendingOpenRoutePicker = openPicker;
    _tvStallSince = 0;
    if (_avEndObs) { [NSNotificationCenter.defaultCenter removeObserver:_avEndObs]; _avEndObs = nil; }
    __weak LPVideoHostView *weakSelf = self;
    _avEndObs = [NSNotificationCenter.defaultCenter addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                                                                object:item queue:NSOperationQueue.mainQueue
                                                            usingBlock:^(NSNotification *n) {
        [weakSelf handlePlaybackEnded];
    }];
    [self attachObserversToPlayer:_avPlayer item:item];
    [_avPlayer replaceCurrentItemWithPlayerItem:item];
    [self updateAirPlayCard];
}

- (void)restartAirPlayStream:(id)sender {
    if (!_avPlayer || !_hlsServer || !_hlsServer.playlistURL) return;
    double cur = [self currentSeconds];
    BOOL wantPlay = _wantsPlay || [self isCurrentlyPlaying];
    _tvReloadCounter++;
    NSString *base = _hlsServer.playlistURL.absoluteString;
    NSRange q = [base rangeOfString:LPS("?")];
    if (q.location != NSNotFound) base = [base substringToIndex:q.location];
    NSURL *freshURL = [NSURL URLWithString:LPFmt("%@?r=%llu", base, _tvReloadCounter)];
    [self swapHlsItemURL:freshURL seekTo:cur wantPlay:wantPlay openPickerOnReady:NO];
    if (sender) LPToastCOnHost([self ownerHost], "Restarting AirPlay stream…");
}

- (void)loadAVChaptersFromAsset:(AVAsset *)asset {
    NSArray<NSLocale *> *locales = asset.availableChapterLocales;
    if (!locales.count) return;
    NSArray<AVTimedMetadataGroup *> *groups = [asset chapterMetadataGroupsWithTitleLocale:locales.firstObject containingItemsWithCommonKeys:nil];
    NSMutableArray<LPChapter *> *chaps = [NSMutableArray arrayWithCapacity:groups.count];
    for (NSUInteger i = 0; i < groups.count; i++) {
        AVTimedMetadataGroup *g = groups[i];
        LPChapter *c = [LPChapter new];
        c.startSec = CMTimeGetSeconds(g.timeRange.start);
        NSString *t = nil;
        for (AVMetadataItem *it in g.items) if (it.stringValue.length) { t = it.stringValue; break; }
        c.title = t ?: [NSString stringWithFormat:@"Chapter %lu", (unsigned long)(i + 1)];
        [chaps addObject:c];
    }
    _chapters = chaps;
    _scrubber.chapters = chaps;
    _scrubber.duration = [self durationSeconds];
    _scrubber.needsDisplay = YES;
}

static void InferSubLangFromFilename(NSString *fileName, NSString **outName, NSString **outLang) {
    NSString *noExt = fileName.stringByDeletingPathExtension;
    NSArray<NSString *> *parts = [noExt componentsSeparatedByString:LPS(".")];
    for (NSInteger i = (NSInteger)parts.count - 1; i >= 1 && i >= (NSInteger)parts.count - 3; i--) {
        NSString *nm = nil, *bcp = nil;
        if (FindSubLangByCode(parts[(NSUInteger)i], NULL, &bcp, &nm)) {
            if (outName) *outName = nm;
            if (outLang) *outLang = bcp;
            return;
        }
    }
    if (outName) *outName = LPS("External Subtitles");
    if (outLang) *outLang = LPS("en");
}

- (void)autoDiscoverSubtitlesForPath:(NSString *)path {
    if (LPIsPhotoURI(path) || LPIsStreamURL(path) || _audioOnly) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *stem = path.stringByDeletingPathExtension;
    NSString *dir = path.stringByDeletingLastPathComponent;
    NSString *baseName = stem.lastPathComponent;
    NSString *prefLang3 = LPDefaultSubtitleLang3();
    NSString *prefBcp = nil;
    if (!FindSubLangByCode(prefLang3, NULL, &prefBcp, NULL) || !prefBcp.length) prefBcp = LPS("en");

    // 1. Exact sibling match (.srt, .vtt, .ass)
    static const char *const kSubExts[3] = {"srt", "vtt", "ass"};
    for (int i = 0; i < 3; i++) {
        NSString *cand = [stem stringByAppendingPathExtension:LPS(kSubExts[i])];
        if ([fm fileExistsAtPath:cand] && [self loadSubtitleURL:[NSURL fileURLWithPath:cand]]) return;
    }

    // 2. Plex-style language-tagged siblings in same folder (e.g. Movie.en.srt, Movie.eng.forced.srt)
    NSArray<NSString *> *dirEntries = [fm contentsOfDirectoryAtPath:dir error:nil];
    NSString *basePrefix = [baseName.lowercaseString stringByAppendingString:LPS(".")];
    NSString *fallbackCand = nil;
    for (NSString *f in dirEntries) {
        NSString *e = f.pathExtension.lowercaseString;
        if (![e isEqualToString:LPS("srt")] && ![e isEqualToString:LPS("vtt")] && ![e isEqualToString:LPS("ass")]) continue;
        NSString *lf = f.lowercaseString;
        if (![lf hasPrefix:basePrefix]) continue;
        NSString *full = [dir stringByAppendingPathComponent:f];
        NSString *tagPart = [[lf substringFromIndex:basePrefix.length] stringByDeletingPathExtension];
        if ([tagPart isEqualToString:prefBcp] || [tagPart isEqualToString:prefLang3] ||
            [tagPart hasPrefix:[prefBcp stringByAppendingString:LPS(".")]] ||
            [tagPart hasPrefix:[prefLang3 stringByAppendingString:LPS(".")]]) {
            if ([self loadSubtitleURL:[NSURL fileURLWithPath:full]]) return;
        }
        if (!fallbackCand) fallbackCand = full;
    }
    if (fallbackCand && [self loadSubtitleURL:[NSURL fileURLWithPath:fallbackCand]]) return;

    // 3. Sibling Subs/ or Subtitles/ folder match
    static const char *const kSubDirs[4] = {"Subs", "Subtitles", "subs", "subtitles"};
    for (int d = 0; d < 4; d++) {
        NSString *subDir = [dir stringByAppendingPathComponent:LPS(kSubDirs[d])];
        for (int i = 0; i < 3; i++) {
            NSString *cand = [[subDir stringByAppendingPathComponent:baseName] stringByAppendingPathExtension:LPS(kSubExts[i])];
            if ([fm fileExistsAtPath:cand] && [self loadSubtitleURL:[NSURL fileURLWithPath:cand]]) return;
        }
        NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:subDir error:nil];
        for (NSString *f in entries) {
            NSString *e = f.pathExtension.lowercaseString;
            if (([e isEqualToString:LPS("srt")] || [e isEqualToString:LPS("vtt")] || [e isEqualToString:LPS("ass")]) &&
                ([f.lowercaseString containsString:prefLang3] || [f.lowercaseString containsString:LPS("eng")])) {
                if ([self loadSubtitleURL:[NSURL fileURLWithPath:[subDir stringByAppendingPathComponent:f]]]) return;
            }
        }
    }

    // 4. Cached previously-fetched subtitle (offline hit by OpenSubtitles hash)
    NSString *hash = LPComputeOpenSubtitlesHash(path, NULL);
    NSString *cacheDir = LPSubtitleCacheDir();
    if (hash.length && cacheDir.length) {
        NSString *cachedSrt = [cacheDir stringByAppendingPathComponent:LPFmt("%@.srt", hash)];
        if ([fm fileExistsAtPath:cachedSrt] && [self loadSubtitleURL:[NSURL fileURLWithPath:cachedSrt]]) {
            NSString *meta = [NSString stringWithContentsOfFile:[cacheDir stringByAppendingPathComponent:LPFmt("%@.meta", hash)]
                                                       encoding:NSUTF8StringEncoding error:nil];
            NSArray<NSString *> *mp = [meta componentsSeparatedByString:LPS("|")];
            if (mp.count >= 2) {
                _externalSubName = mp[0];
                _externalSubLang = mp[1];
            }
        }
    }
}

- (void)autoFetchSubtitleSilent:(BOOL)silent {
    if (_compactMode || _audioOnly || !_path.length || LPIsPhotoURI(_path) || LPIsStreamURL(_path)) return;
    uint64_t gen = _openGen;
    NSString *srcPath = _path;
    NSString *lang3 = LPDefaultSubtitleLang3();
    NSInteger fpsMilli = [self currentVideoFpsMilli];
    if (!silent) LPToastCOnHost([self ownerHost], "Searching OpenSubtitles…");
    __weak LPVideoHostView *weakSelf = self;
    LPSearchOnlineSubtitles(nil, srcPath, lang3, fpsMilli, ^(NSArray<LPOnlineSubResult *> *results, NSString *matchedTitle, NSString *errorMsg) {
        LPVideoHostView *s = weakSelf;
        if (!s || s->_openGen != gen || ![s->_path isEqual:srcPath]) return;
        LPOnlineSubResult *best = results.firstObject;
        if (!best) {
            if (!silent) LPToastOnHost([s ownerHost], errorMsg ?: LPS("No matching subtitles found"));
            return;
        }
        BOOL saveDisk = [NSUserDefaults.standardUserDefaults boolForKey:LPS("onlineSubtitlesSaveDisk")];
        LPDownloadOnlineSubtitle(best, srcPath, saveDisk, ^(NSArray<LPSubCue *> *cues, NSString *savedPath, NSString *dlErr) {
            LPVideoHostView *s2 = weakSelf;
            if (!s2 || s2->_openGen != gen || ![s2->_path isEqual:srcPath]) return;
            if (!cues.count) {
                if (!silent) LPToastOnHost([s2 ownerHost], dlErr ?: LPS("Couldn’t download subtitle"));
                return;
            }
            s2->_externalSubs = cues;
            s2->_externalSubName = best.langName ?: LPS("Subtitles");
            s2->_externalSubLang = best.bcp47 ?: LPS("en");
            s2->_externalSubsEnabled = YES;
            if (s2->_engine) [s2->_engine selectSubtitleTrack:0];
            s2.needsLayout = YES;
            [s2 updateUI];
            [s2 reloadAirPlaySubtitlesIfNeeded];
            NSString *tag = best.isHashMatch ? LPS(" (Exact Match)") : LPS("");
            LPToastOnHost([s2 ownerHost], LPFmt("Loaded %@ subtitle%@", s2->_externalSubName, tag));
        });
    });
}

- (void)onOnlineSubtitlesToggled:(BOOL)enabled {
    if (!enabled || _audioOnly || !_path.length) return;
    BOOL hasSub = (_externalSubsEnabled && _externalSubs.count > 0) ||
                  (_engine && _engine.activeSubtitleTrack != 0) ||
                  [self hasActiveAVLegibleTrack];
    if (!hasSub) [self autoFetchSubtitleSilent:NO];
}

- (void)presentOnlineSubtitleSearch {
    if (_audioOnly || !_path.length || LPIsPhotoURI(_path) || LPIsStreamURL(_path)) return;
    if (![NSUserDefaults.standardUserDefaults boolForKey:LPS("onlineSubtitlesEnabled")]) {
        NSAlert *alert = [NSAlert new];
        alert.messageText = LPS("Enable Online Subtitles?");
        alert.informativeText = LPS("Redroom can search and download matching subtitles using your video title and file hash via OpenSubtitles. You can disable this anytime in Playback → Auto-Fetch Online Subtitles.");
        [alert addButtonWithTitle:LPS("Enable & Search")];
        [alert addButtonWithTitle:LPS("Cancel")];
        [alert beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse resp) {
            if (resp != NSAlertFirstButtonReturn) return;
            [NSUserDefaults.standardUserDefaults setBool:YES forKey:LPS("onlineSubtitlesEnabled")];
            appDelegate.commands[LPS("onlineSubtitles")].state = NSControlStateValueOn;
            [self presentOnlineSubtitleSearch];
        }];
        return;
    }
    NSString *srcPath = _path;
    uint64_t gen = _openGen;
    LPSubtitleSearchSheet *sheet = [LPSubtitleSearchSheet new];
    sheet.videoFpsMilli = [self currentVideoFpsMilli];
    __weak LPVideoHostView *weakSelf = self;
    sheet.onPick = ^(NSArray<LPSubCue *> *cues, LPOnlineSubResult *res, NSString *savedPath) {
        LPVideoHostView *s = weakSelf;
        if (!s || s->_openGen != gen || ![s->_path isEqual:srcPath]) return;
        s->_externalSubs = cues;
        s->_externalSubName = res.langName ?: LPS("Subtitles");
        s->_externalSubLang = res.bcp47 ?: LPS("en");
        s->_externalSubsEnabled = YES;
        if (s->_engine) [s->_engine selectSubtitleTrack:0];
        s.needsLayout = YES;
        [s updateUI];
        [s reloadAirPlaySubtitlesIfNeeded];
        NSString *msg = savedPath.length ? LPFmt("Loaded & saved %@", savedPath.lastPathComponent)
                                         : LPFmt("Loaded %@ subtitle", s->_externalSubName);
        LPToastOnHost([s ownerHost], msg);
    };
    [sheet presentOnWindow:self.window forPath:srcPath];
}

- (void)openStreamURL:(NSURL *)url {
    if (!url) return;
    [self openPath:url.absoluteString];
}

static void StopHlsServerGracefully(LPHlsServer *srv) {
    if (!srv) return;
    // Allow any in-flight TCP GET from Apple TV to complete cleanly instead of sending ECONNRESET.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        [srv stop];
    });
}

- (void)detachLocalVideoKeepingAirPlay {
    _airplayGen++;
    _openGen++;
    if (!_compactMode && _path.length && !_photoCasting) SaveResumePosition(_path, [self currentSeconds], [self durationSeconds]);
    [_uiTimer invalidate]; _uiTimer = nil;
    [_hideHudTimer invalidate]; _hideHudTimer = nil;
    [_singleClickTimer invalidate]; _singleClickTimer = nil;
    [_hold2xTimer invalidate]; _hold2xTimer = nil;
    [_badgeTimer invalidate]; _badgeTimer = nil;
    [_subSyncTimer invalidate]; _subSyncTimer = nil;
    [_resumeTimer invalidate]; _resumeTimer = nil;
    _resumePill.hidden = YES;
    [self dismissFrameTextOverlay];
    [self setCinemaChromeVisible:YES];
    _ambientBg.image = nil;
    _ambientBg.hidden = YES;
    _scrubber.waveform = nil;
    [_avPreviewGen cancelAllCGImageGeneration]; _avPreviewGen = nil;
    [_mkvPreviewGen invalidate]; _mkvPreviewGen = nil;
    if (_engine) { [_engine close]; [_engine.displayLayer removeFromSuperlayer]; _engine = nil; }
    _subLabel.hidden = YES;
    _audioCard.hidden = YES;
    _airplayCard.hidden = YES;
    _previewCard.hidden = YES;
    _path = nil;
}

- (void)castPhotoImage:(NSImage *)image path:(NSString *)path openPicker:(BOOL)openPicker {
    if (!image) return;
    CGImageRef cg = [image CGImageForProposedRect:NULL context:nil hints:nil];
    if (!cg) return;
    CGImageRetain(cg);
    _photoCasting = YES;
    _audioOnly = NO;
    _path = path;
    _routeDetector.routeDetectionEnabled = YES;
    NSString *title = path.length ? path.lastPathComponent.stringByDeletingPathExtension : LPS("Photo");
    uint64_t gen = ++_airplayGen;
    BOOL reusePhotoSrv = (_hlsServer != nil && _hlsServer.isPhotoMode);
    LPHlsServer *existingPhotoSrv = reusePhotoSrv ? _hlsServer : nil;
    __weak LPVideoHostView *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSURL *url = nil;
        LPHlsServer *newSrv = nil;
        if (existingPhotoSrv) {
            url = [existingPhotoSrv updatePhotoCGImage:cg title:title];
        } else {
            LPHlsServer *srv = [LPHlsServer new];
            if ([srv startWithPhotoCGImage:cg title:title]) {
                newSrv = srv;
                url = srv.playlistURL;
            }
        }
        CGImageRelease(cg);
        dispatch_async(dispatch_get_main_queue(), ^{
            LPVideoHostView *s = weakSelf;
            if (!s || s->_airplayGen != gen || !url) {
                if (newSrv) [newSrv stop];
                return;
            }
            if (newSrv) {
                LPHlsServer *oldSrv = s->_hlsServer;
                s->_hlsServer = newSrv;
                StopHlsServerGracefully(oldSrv);
            }
            if (!s->_avPlayer) {
                s->_avPlayer = [AVPlayer new];
                s->_avPlayer.allowsExternalPlayback = YES;
                s->_avPlayer.muted = YES;
                s->_routePicker.player = s->_avPlayer;
            }
            if (!s->_avLayer) {
                s->_avLayer = [AVPlayerLayer playerLayerWithPlayer:s->_avPlayer];
                s->_avLayer.frame = s->_videoSurface.bounds;
                s->_avLayer.videoGravity = AVLayerVideoGravityResizeAspect;
                [s->_videoSurface.layer addSublayer:s->_avLayer];
            }
            [s swapHlsItemURL:url seekTo:0.0 wantPlay:YES openPickerOnReady:openPicker];
            if (s->_hlsServer.isLocalhostOnly && openPicker) {
                LPToastCOnHost([s ownerHost], "Connect Mac to Wi-Fi or Ethernet to AirPlay");
            }
            // Update Now Playing with photo artwork
            if (!s->_compactMode) {
                activeMediaHost = s;
                s->_videoArtwork = image;
                MPNowPlayingInfoCenter *center = [MPNowPlayingInfoCenter defaultCenter];
                NSMutableDictionary *info = [NSMutableDictionary dictionary];
                info[MPMediaItemPropertyTitle] = title;
                info[MPMediaItemPropertyArtwork] = [[MPMediaItemArtwork alloc] initWithBoundsSize:image.size
                    requestHandler:^NSImage *(CGSize sz) { return image; }];
                center.nowPlayingInfo = info;
                center.playbackState = MPNowPlayingPlaybackStatePlaying;
            }
            LPUpdateToolbarForContext([s ownerHost]);
        });
    });
}

- (void)openPath:(NSString *)path {
    // Stay continuously connected to Apple TV or Chromecast / Google TV across episodes and tracks!
    BOOL keepAirPlay = (!_compactMode && _avPlayer != nil && _avPlayer.isExternalPlaybackActive);
    BOOL keepCast = (!_compactMode && !keepAirPlay && _castSession != nil && _castSession.isConnected);
    LPCastDevice *keptCastDev = keepCast ? _castSession.device : nil;
    LPCastSession *keptCastSess = keepCast ? _castSession : nil;
    LPHlsServer *keptCastSrv = keepCast ? _castServer : nil;
    AVPlayer *keptPlayer = keepAirPlay ? _avPlayer : nil;
    AVPlayerLayer *keptLayer = keepAirPlay ? _avLayer : nil;
    AVPictureInPictureController *keptPip = keepAirPlay ? _pip : nil;
    LPHlsServer *keptOldSrv = keepAirPlay ? _hlsServer : nil;
    if (keepAirPlay) {
        [self detachObservers];
        if (_avEndObs) { [NSNotificationCenter.defaultCenter removeObserver:_avEndObs]; _avEndObs = nil; }
        _avPlayer = nil; _avLayer = nil; _pip = nil; _hlsServer = nil;
    }
    if (keepCast) {
        _castSession = nil; _castServer = nil;
    }
    [self stop];
    if (keepAirPlay) {
        _avPlayer = keptPlayer;
        _avLayer = keptLayer;
        _pip = keptPip;
        _routePicker.player = _avPlayer;
    }
    if (keepCast) {
        _castSession = keptCastSess;
        _castServer = keptCastSrv;
    }
    _photoCasting = NO;
    _castPhotoMode = NO;
    _openGen++;
    _path = path;
    _routeDetector.routeDetectionEnabled = !_compactMode;
    if (!_compactMode) activeMediaHost = self;
    _isDemuxed = LPIsDemuxedPath(path);
    _audioOnly = LPIsAudioPath(path);
    _chapters = @[];
    _scrubber.chapters = @[];
    _scrubber.waveform = nil;
    _scrubber.abStart = -1.0; _scrubber.abEnd = -1.0;
    _scrubber.trimMode = NO;
    _trimMode = NO;
    [self hideResumePill];
    [self dismissFrameTextOverlay];
    [self setCinemaChromeVisible:YES];
    _ambientBg.image = nil;
    _ambientBg.hidden = YES;
    _externalSubs = nil;
    _externalSubName = nil;
    _externalSubLang = nil;
    _externalSubsEnabled = NO;
    _subDelaySec = _compactMode ? 0.0 : LoadSubDelay(path);
    _wantsPlay = YES;
    _pendingOpenRoutePicker = NO;
    _pendingInitialSeekSec = -1.0;
    _pendingInitialPlay = NO;
    _tvStallSince = 0;
    _tvRecoveryAttempts = 0;
    _savedAudioTrack = 0;
    _savedSubTrack = 0;
    _videoArtwork = nil;
    _videoArtworkJPEG = nil;
    _abStart = -1.0; _abEnd = -1.0;
    _aspectMode = 0; _rotQuarter = 0;
    _zoom = 1.0; _panX = 0; _panY = 0;
    _speed = 1.0f;
    _holding2x = NO;
    if (_startMuted) _muted = YES;
    _muteBtn.image = LPSymbol(_muted ? LPS("speaker.slash.fill") : LPS("speaker.wave.2.fill"));
    _speedBtn.title = LPS("1×");
    _subLabel.hidden = YES;
    _audioCard.hidden = YES;
    _airplayCard.hidden = !(keepAirPlay || keepCast);
    _airplayRetryBtn.hidden = YES;
    _previewCard.hidden = YES;
    _lastPreviewThumb = nil;
    _lastPreviewReqSec = -999.0;
    _volBar.value = _volume;

    if (!_compactMode) [self autoDiscoverSubtitlesForPath:path];

    double resumeSec = _compactMode ? 0.0 : LoadResumePosition(path);

    if (keepCast && keptCastDev) {
        // Continuous Chromecast / Google TV casting across episodes or audio tracks on the same session!
        if (_audioOnly) [self setupAudioCardForPath:path asset:LPIsDemuxedPath(path) ? nil : [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil]];
        else if (LPIsDemuxedPath(path)) _mkvPreviewGen = [[LPMkvPreviewGen alloc] initWithPath:path];
        if (resumeSec > 5.0) _pendingInitialSeekSec = resumeSec;
        [self captureVideoArtworkForPath:path asset:nil];
        [self startChromecastToDevice:keptCastDev];
    } else if (keepAirPlay && !_audioOnly && (_isDemuxed || (_externalSubsEnabled && _externalSubs.count > 0 && !LPIsPhotoURI(path) && !LPIsStreamURL(path)))) {
        // Continuous AirPlay across MKV/TS/FLV or MP4+subs episodes on the exact same Apple TV session!
        _hlsServer = keptOldSrv;
        _isDemuxed = NO;
        _avPlayer.muted = _muted;
        _avPlayer.volume = MIN(1.0f, _volume);
        if (LPIsDemuxedPath(path)) _mkvPreviewGen = [[LPMkvPreviewGen alloc] initWithPath:path];
        if (resumeSec > 5.0) _pendingInitialSeekSec = resumeSec;
        [self startHlsStreamAndOpenPicker:NO];
        [self captureVideoArtworkForPath:path asset:nil];
    } else if (_isDemuxed) {
        StopHlsServerGracefully(keptOldSrv);
        _engine = [LPMediaEngine new];
        _engine.loop = _loop;
        _engine.muted = _muted;
        _engine.volume = _volume;
        __weak LPVideoHostView *weakSelf = self;
        _engine.onEOF = ^{ [weakSelf handlePlaybackEnded]; };
        if ([_engine openPath:path]) {
            _audioOnly = !_engine.hasVideo;
            _chapters = _engine.chapters;
            _scrubber.chapters = _chapters;
            _scrubber.duration = _engine.duration;
            [self applyPreferredLanguages];
            if (_audioOnly) {
                [self setupAudioCardForPath:path asset:nil];
            } else {
                _mkvPreviewGen = [[LPMkvPreviewGen alloc] initWithPath:path];
                _engine.displayLayer.frame = _videoSurface.bounds;
                [_videoSurface.layer addSublayer:_engine.displayLayer];
                if (AVPictureInPictureController.isPictureInPictureSupported) {
                    AVPictureInPictureControllerContentSource *src =
                        [[AVPictureInPictureControllerContentSource alloc]
                            initWithSampleBufferDisplayLayer:_engine.displayLayer playbackDelegate:_engine];
                    _pip = [[AVPictureInPictureController alloc] initWithContentSource:src];
                    _pip.delegate = self;
                }
                [self captureVideoArtworkForPath:path asset:nil];
            }
            _routePicker.player = nil;
            if (resumeSec > 5.0 && _engine.duration > 60.0 && resumeSec < _engine.duration * 0.95) {
                [_engine seekToSeconds:resumeSec];
                [self showResumePillAtSeconds:resumeSec];
            }
            [_engine play];
            [self setSleepPrevented:YES];
        } else {
            _engine = nil;
            LPToastC("Unsupported container or codec");
        }
    } else {
        StopHlsServerGracefully(keptOldSrv);
        if (!_avPlayer) {
            _avPlayer = [AVPlayer new];
            _avPlayer.allowsExternalPlayback = YES;
        }
        _avPlayer.muted = _muted;
        _avPlayer.volume = MIN(1.0f, _volume);
        _routePicker.player = _avPlayer;

        if (!_audioOnly && !_avLayer) {
            _avLayer = [AVPlayerLayer playerLayerWithPlayer:_avPlayer];
            _avLayer.frame = _videoSurface.bounds;
            _avLayer.videoGravity = AVLayerVideoGravityResizeAspect;
            [_videoSurface.layer addSublayer:_avLayer];
            if (AVPictureInPictureController.isPictureInPictureSupported) {
                _pip = [[AVPictureInPictureController alloc] initWithPlayerLayer:_avLayer];
                _pip.delegate = self;
            }
        }

        __weak LPVideoHostView *weakSelf = self;
        void (^attachItem)(AVPlayerItem *) = ^(AVPlayerItem *item) {
            LPVideoHostView *s = weakSelf;
            if (!s || ![s->_path isEqual:path] || !item) return;
            if (s->_volume > 1.01f) [s attachBoostMixToItem:item];
            [s attachObserversToPlayer:s->_avPlayer item:item];
            [s->_avPlayer replaceCurrentItemWithPlayerItem:item];
            if (s->_audioOnly) {
                [s setupAudioCardForPath:path asset:item.asset];
            } else {
                [s loadAVChaptersFromAsset:item.asset];
                [s captureVideoArtworkForPath:path asset:item.asset];
                if (!LPIsStreamURL(path)) {
                    s->_avPreviewGen = [AVAssetImageGenerator assetImageGeneratorWithAsset:item.asset];
                    s->_avPreviewGen.appliesPreferredTrackTransform = YES;
                    s->_avPreviewGen.maximumSize = CGSizeMake(320, 180);
                    s->_avPreviewGen.requestedTimeToleranceBefore = CMTimeMake(1, 2);
                    s->_avPreviewGen.requestedTimeToleranceAfter = CMTimeMake(1, 2);
                }
            }
            if (s->_avEndObs) [NSNotificationCenter.defaultCenter removeObserver:s->_avEndObs];
            s->_avEndObs = [NSNotificationCenter.defaultCenter addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                                                                           object:item queue:NSOperationQueue.mainQueue
                                                                       usingBlock:^(NSNotification *n) {
                [weakSelf handlePlaybackEnded];
            }];
            double dur = CMTimeGetSeconds(item.asset.duration);
            if (resumeSec > 5.0 && isfinite(dur) && dur > 60.0 && resumeSec < dur * 0.95) {
                [s->_avPlayer seekToTime:CMTimeMakeWithSeconds(resumeSec, 600)
                         toleranceBefore:CMTimeMake(1, 2) toleranceAfter:CMTimeMake(1, 2)];
                [s showResumePillAtSeconds:resumeSec];
            }
            s->_wantsPlay = YES;
            [s->_avPlayer play];
            if (fabsf(s->_speed - 1.0f) > 0.01f) s->_avPlayer.rate = s->_speed;
            [s setSleepPrevented:YES];
            [s syncNowPlayingInfo];
        };
        if (LPIsStreamURL(path)) attachItem([AVPlayerItem playerItemWithURL:[NSURL URLWithString:path]]);
        else if (LPIsPhotoURI(path)) LPPhotoRequestPlayerItem(path, attachItem);
        else attachItem([AVPlayerItem playerItemWithURL:[NSURL fileURLWithPath:path]]);
    }

    // Opt-in Plex-style automatic online subtitle pull when no local/embedded subtitle is active.
    if (!_compactMode && !_audioOnly && !_externalSubs.count &&
        !(_engine && _engine.activeSubtitleTrack != 0) &&
        !LPIsPhotoURI(path) && !LPIsStreamURL(path) &&
        [NSUserDefaults.standardUserDefaults boolForKey:LPS("onlineSubtitlesEnabled")]) {
        [self autoFetchSubtitleSilent:YES];
    }

    [self syncNowPlayingInfo];
    if (_compactMode) _hud.alphaValue = 0.0;
    else { _hud.alphaValue = 1.0; [self scheduleHudHideAfter:0.85]; }
    __weak LPVideoHostView *weakSelf = self;
    _uiTimer = [NSTimer scheduledTimerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *t) {
        [weakSelf updateUI];
    }];
    self.needsLayout = YES;
}

- (void)handlePlaybackEnded {
    if (_loop) {
        [self seekTo:0];
        _wantsPlay = YES;
        if (_engine) [_engine play];
        else {
            [_avPlayer play];
            if (fabsf(_speed - 1.0f) > 0.01f) _avPlayer.rate = _speed;
        }
        return;
    }
    if (!_compactMode && _path.length) SaveResumePosition(_path, 0, [self durationSeconds]);
    [self setSleepPrevented:NO];
    [self syncNowPlayingInfo];
    if (!_compactMode && (_audioOnly || [NSUserDefaults.standardUserDefaults boolForKey:LPS("autoPlayNext")])) {
        LPHost *owner = [self ownerHost];
        if (owner) [owner dispatch:LPS("next") value:@"" number:0];
    }
}

- (void)teardownPlayers {
    _airplayPreparing = NO;
    _pendingInitialSeekSec = -1.0;
    _pendingInitialPlay = NO;
    _tvStallSince = 0;
    _tvRecoveryAttempts = 0;
    [self detachObservers];
    if (_pip.isPictureInPictureActive) [_pip stopPictureInPicture];
    _pip = nil;
    _routePicker.player = nil;
    if (_avEndObs) { [NSNotificationCenter.defaultCenter removeObserver:_avEndObs]; _avEndObs = nil; }
    _boostCtx = NULL;
    if (_avPlayer) {
        [_avPlayer pause];
        [_avPlayer replaceCurrentItemWithPlayerItem:nil];
        _avPlayer = nil;
    }
    if (_avLayer) { [_avLayer removeFromSuperlayer]; _avLayer = nil; }
    if (_engine) { [_engine close]; [_engine.displayLayer removeFromSuperlayer]; _engine = nil; }
    if (_hlsServer) { [_hlsServer stop]; _hlsServer = nil; }
    if (_castSession) { [_castSession disconnectAndStopApp:NO]; _castSession = nil; }
    if (_castServer) { [_castServer stop]; _castServer = nil; }
    _castTracks = nil;
    _castPhotoMode = NO;
    _castPreparing = NO;
    if (_remuxTempPath) { [NSFileManager.defaultManager removeItemAtPath:_remuxTempPath error:nil]; _remuxTempPath = nil; }
    _airplayCard.hidden = YES;
    _airplayRetryBtn.hidden = YES;
}

- (void)stop {
    _airplayGen++;
    _openGen++;
    _photoCasting = NO;
    _pendingOpenRoutePicker = NO;
    _routeDetector.routeDetectionEnabled = NO;
    if (!_compactMode && _path.length) SaveResumePosition(_path, [self currentSeconds], [self durationSeconds]);
    [self setSleepPrevented:NO];
    [_uiTimer invalidate]; _uiTimer = nil;
    [_hideHudTimer invalidate]; _hideHudTimer = nil;
    [_singleClickTimer invalidate]; _singleClickTimer = nil;
    [_hold2xTimer invalidate]; _hold2xTimer = nil;
    [_badgeTimer invalidate]; _badgeTimer = nil;
    [_subSyncTimer invalidate]; _subSyncTimer = nil;
    [_resumeTimer invalidate]; _resumeTimer = nil;
    _resumePill.hidden = YES;
    [self dismissFrameTextOverlay];
    [self setCinemaChromeVisible:YES];
    _ambientBg.image = nil;
    _ambientBg.hidden = YES;
    _scrubber.waveform = nil;
    _holding2x = NO;
    _panDragging = NO; _panMoved = NO;
    _zoom = 1.0; _panX = 0; _panY = 0;
    _trimMode = NO;
    _scrubber.trimMode = NO;
    _previewCard.hidden = YES;
    _centerBadge.alphaValue = 0;
    [_avPreviewGen cancelAllCGImageGeneration];
    _avPreviewGen = nil;
    [_mkvPreviewGen invalidate];
    _mkvPreviewGen = nil;
    [self teardownPlayers];
    if (activeMediaHost == self) {
        [MPNowPlayingInfoCenter defaultCenter].nowPlayingInfo = nil;
        [MPNowPlayingInfoCenter defaultCenter].playbackState = MPNowPlayingPlaybackStateStopped;
        activeMediaHost = nil;
    }
    _subLabel.hidden = YES;
    _audioCard.hidden = YES;
    _airplayCard.hidden = YES;
    _path = nil;
    LPUpdateToolbarForContext([self ownerHost]);
}

- (double)durationSeconds {
    if ([self isChromecastCasting]) {
        double d = _castSession.duration;
        return d > 0 ? d : _castKnownDuration;
    }
    if (_engine) return _engine.duration;
    CMTime d = _avPlayer.currentItem.duration;
    double sec = CMTIME_IS_NUMERIC(d) ? CMTimeGetSeconds(d) : 0.0;
    return isfinite(sec) && sec > 0 ? sec : 0.0;
}

- (double)currentSeconds {
    if ([self isChromecastCasting]) return _castSession.currentTime;
    if (_engine) return [_engine currentTime];
    CMTime t = _avPlayer.currentTime;
    double sec = CMTIME_IS_NUMERIC(t) ? CMTimeGetSeconds(t) : 0.0;
    return isfinite(sec) && sec >= 0 ? sec : 0.0;
}

- (BOOL)isCurrentlyPlaying {
    if ([self isChromecastCasting]) return _castSession.isPlaying || (_castSession.isBuffering && _wantsPlay);
    if (_engine) return [_engine isPlaying];
    if (!_avPlayer) return NO;
    AVPlayerTimeControlStatus st = _avPlayer.timeControlStatus;
    if (st == AVPlayerTimeControlStatusPlaying) return YES;
    if (st == AVPlayerTimeControlStatusWaitingToPlayAtSpecifiedRate) return _wantsPlay || (_avPlayer.rate > 0.0f);
    return NO;
}

- (void)updateUI {
    double cur = [self currentSeconds], dur = [self durationSeconds];
    if (_abStart >= 0 && _abEnd > _abStart && cur >= _abEnd && [self isCurrentlyPlaying]) {
        [self seekTo:_abStart];
        cur = _abStart;
    }
    if (!_scrubber.dragging && dur > 0) {
        _scrubber.duration = dur;
        _scrubber.currentTime = MIN(dur, cur);
        _scrubber.needsDisplay = YES;
    }
    _elapsedLabel.stringValue = LPFormatDuration(cur);
    _remainBtn.title = (_showRemaining && dur > 0)
        ? [@"−" stringByAppendingString:LPFormatDuration(MAX(0, dur - cur))]
        : LPFormatDuration(dur);
    BOOL playing = [self isCurrentlyPlaying];
    BOOL buffering = [self isBuffering];
    BOOL casting = [self isAirPlayCasting];
    _playBtn.image = LPSymbol(playing ? LPS("pause.fill") : LPS("play.fill"));
    NSString *playTip = LPS(buffering ? "Buffering… (Space to Pause)"
                            : (playing ? "Pause (Space / K)" : "Play (Space / K)"));
    if (![_playBtn.toolTip isEqualToString:playTip]) _playBtn.toolTip = playTip;
    NSString *muteTip = LPS(_muted ? "Unmute (M)" : "Mute (M)");
    if (![_muteBtn.toolTip isEqualToString:muteTip]) _muteBtn.toolTip = muteTip;
    if (!_fsBtn.hidden) {
        BOOL inFS = (self.window && (self.window.styleMask & NSWindowStyleMaskFullScreen));
        _fsBtn.image = LPSymbol(LPS(inFS ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"));
        NSString *fsTip = LPS(inFS ? "Exit Full Screen (F)" : "Full Screen (F)");
        if (![_fsBtn.toolTip isEqualToString:fsTip]) _fsBtn.toolTip = fsTip;
    }
    [self setSleepPrevented:playing];

    // Conservative AirPlay buffering check: ONLY react to genuine AVPlayer waiting state (never disrupt
    // smooth TV playback when AirPlay currentTime heartbeats pause between ticks!).
    if (casting && _wantsPlay && _avPlayer && !_scrubber.dragging) {
        CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
        if (!buffering) {
            _tvLastSec = cur;
            _tvStallSince = 0;
            _tvRecoveryAttempts = 0;
        } else {
            if (_tvStallSince == 0) _tvStallSince = now;
            double stalledSec = now - _tvStallSince;
            if (stalledSec >= 8.0 && _tvRecoveryAttempts == 0) {
                _tvRecoveryAttempts = 1;
                [_avPlayer play];
                if (fabsf(_speed - 1.0f) > 0.01f) _avPlayer.rate = _speed;
            }
        }
        [self updateAirPlayCard];
    } else if (casting) {
        [self updateAirPlayCard];
    }

    // Refresh Now Playing periodically (~every 1s at 20Hz)
    static int npTick = 0;
    if ((++npTick % 20) == 0 && activeMediaHost == self) [self syncNowPlayingInfo];

    // Local subtitle overlay (suppressed during AirPlay, Chromecast, or native AVPlayer legible subs)
    BOOL hideLocalSub = casting || [self isChromecastCasting] || [self hasActiveAVLegibleTrack];
    int64_t ms = (int64_t)((cur - _subDelaySec) * 1000.0);
    NSString *subText = @"";
    if (!hideLocalSub) {
        if (_externalSubsEnabled && _externalSubs.count) {
            for (LPSubCue *c in _externalSubs) {
                if (ms >= c.startMs && ms <= c.endMs) { subText = c.text; break; }
                if (c.startMs > ms) break;
            }
        } else if (_engine && _engine.activeSubtitleTrack) {
            subText = [_engine embeddedSubtitleAtMs:ms];
        }
    }
    if (subText.length) {
        if (![_subLabel.stringValue isEqualToString:subText] || _subLabel.hidden) {
            _subLabel.stringValue = subText;
            _subLabel.hidden = NO;
            self.needsLayout = YES;
        }
    } else if (!_subLabel.hidden) {
        _subLabel.hidden = YES;
    }
}

- (void)toggleRemainingTime:(id)sender {
    _showRemaining = !_showRemaining;
    [NSUserDefaults.standardUserDefaults setBool:_showRemaining forKey:LPS("videoShowRemaining")];
    [self updateUI];
}

- (void)togglePlay:(id)sender {
    activeMediaHost = self;
    BOOL wasPlaying = [self isCurrentlyPlaying];
    if (wasPlaying) {
        _wantsPlay = NO;
        _tvStallSince = 0;
        if ([self isChromecastCasting]) [_castSession pause];
        else if (_engine) [_engine pause];
        else [_avPlayer pause];
        if (_path.length) SaveResumePosition(_path, [self currentSeconds], [self durationSeconds]);
    } else {
        [self dismissFrameTextOverlay];
        _wantsPlay = YES;
        _tvStallSince = 0;
        _tvRecoveryAttempts = 0;
        double cur = [self currentSeconds], dur = [self durationSeconds];
        if (dur > 0 && cur >= dur - 0.15) [self seekTo:0];
        if ([self isChromecastCasting]) [_castSession play];
        else if (_engine) [_engine play];
        else {
            [_avPlayer play];
            if (fabsf(_speed - 1.0f) > 0.01f) _avPlayer.rate = _speed;
        }
    }
    [self updateAirPlayCard];
    [self updateUI];
    [self syncNowPlayingInfo];
    if (_compactMode) _hud.alphaValue = 0.0;
    else if (wasPlaying) [self showHudTemporarily];
    else [self scheduleHudHideAfter:0.45];
    if (!sender) [self flashCenterBadge:wasPlaying ? LPS("Paused") : LPS("Playing") persistent:NO];
}

- (void)seekTo:(double)seconds {
    BOOL tolerant = (_hlsServer != nil || [self isAirPlayCasting]);
    [self seekTo:seconds tolerant:tolerant];
}

- (void)seekTo:(double)seconds tolerant:(BOOL)tolerant {
    [self dismissFrameTextOverlay];
    double dur = [self durationSeconds];
    double target = dur > 0 ? MAX(0, MIN(dur, seconds)) : MAX(0, seconds);
    if ([self isChromecastCasting]) {
        [_castSession seekTo:target];
    } else if (_engine) [_engine seekToSeconds:target];
    else if (_avPlayer) {
        CMTime tol = tolerant ? CMTimeMake(1, 2) : kCMTimeZero;
        [_avPlayer seekToTime:CMTimeMakeWithSeconds(target, 600) toleranceBefore:tol toleranceAfter:tol];
        _tvStallSince = 0;
        _tvLastSec = target;
    }
    _scrubber.currentTime = target;
    _scrubber.needsDisplay = YES;
    [self updateUI];
    [self syncNowPlayingInfo];
}

- (void)seekBy:(double)delta announce:(BOOL)announce {
    [self seekTo:[self currentSeconds] + delta];
    if (announce) {
        NSString *lbl = (delta >= 0) ? [NSString stringWithFormat:@"+%.0fs", delta]
                                     : [NSString stringWithFormat:@"−%.0fs", fabs(delta)];
        [self flashCenterBadge:lbl persistent:NO];
    }
    [self showHudTemporarily];
}

- (void)hitBack10:(id)sender { [self seekBy:-10.0 announce:YES]; }
- (void)hitFwd10:(id)sender  { [self seekBy:10.0 announce:YES]; }

- (void)applyVolume:(float)vol announce:(BOOL)announce {
    _volume = MAX(0.0f, MIN(2.0f, vol));
    _volBar.value = _volume;
    _volBar.needsDisplay = YES;
    if (_muted && _volume > 0) _muted = NO;
    if ([self isChromecastCasting]) [_castSession setVolume:MIN(1.0f, _volume) muted:_muted];
    if (_engine) { _engine.muted = _muted; _engine.volume = _volume; }
    if (_avPlayer) {
        _avPlayer.muted = _muted;
        _avPlayer.volume = MIN(1.0f, _volume);
        if (_volume > 1.01f && !_boostCtx && _avPlayer.currentItem && ![self isAirPlayCasting]) {
            [self attachBoostMixToItem:_avPlayer.currentItem];
        }
        if (_boostCtx) atomic_store(&_boostCtx->gain, MAX(1.0f, _volume));
    }
    NSString *sym = (_muted || _volume < 0.01f) ? LPS("speaker.slash.fill")
                  : (_volume > 1.05f ? LPS("speaker.wave.3.fill") : LPS("speaker.wave.2.fill"));
    _muteBtn.image = LPSymbol(sym);
    _muteBtn.contentTintColor = (_volume > 1.05f) ? [NSColor colorWithRed:1.0 green:0.35 blue:0.40 alpha:1.0] : NSColor.whiteColor;
    if (announce) {
        [self flashCenterBadge:[NSString stringWithFormat:@"Volume %ld%%%@",
                                (long)llround(_volume * 100), _volume > 1.05f ? LPS(" Boost") : @""] persistent:NO];
    }
}

- (void)applySpeed:(float)next announce:(BOOL)announce {
    _speed = MAX(0.25f, MIN(4.0f, next));
    _speedBtn.title = (fabsf(_speed - roundf(_speed)) < 0.01f)
        ? LPFmt("%.0f×", _speed)
        : LPFmt("%.2g×", _speed);
    if ([self isChromecastCasting]) [_castSession setPlaybackRate:_speed];
    else if (_engine) _engine.rate = _speed;
    else if (_avPlayer.rate > 0) _avPlayer.rate = _speed;
    [self syncNowPlayingInfo];
    if (announce) [self flashCenterBadge:LPFmt("Speed %@", _speedBtn.title) persistent:NO];
    self.needsLayout = YES;
    [self showHudTemporarily];
}

- (void)cycleSpeed:(id)sender {
    static const float steps[] = {0.25f, 0.5f, 0.75f, 1.0f, 1.25f, 1.5f, 2.0f, 3.0f, 4.0f};
    for (int i = 0; i < 9; i++) {
        if (_speed < steps[i] - 0.01f) { [self applySpeed:steps[i] announce:YES]; return; }
    }
    [self applySpeed:1.0f announce:YES];
}

- (void)toggleLoop:(id)sender {
    _loop = !_loop;
    if (_engine) _engine.loop = _loop;
    LPToast(LPS(_loop ? "Loop playback on" : "Loop playback off"));
}

- (void)toggleMute:(id)sender {
    _muted = !_muted;
    if ([self isChromecastCasting]) [_castSession setVolume:MIN(1.0f, _volume) muted:_muted];
    else if (_engine) _engine.muted = _muted;
    else _avPlayer.muted = _muted;
    _muteBtn.image = LPSymbol(_muted ? LPS("speaker.slash.fill") : LPS("speaker.wave.2.fill"));
    [self flashCenterBadge:_muted ? LPS("Muted") : LPS("Unmuted") persistent:NO];
}

- (void)toggleFullScreenBtn:(id)sender {
    [self.window toggleFullScreen:nil];
}

- (void)updateTrimLabel {
    double s = _scrubber.trimStart, e = _scrubber.trimEnd;
    _trimInfoLabel.stringValue = [NSString stringWithFormat:@"Trim  %@ – %@  (%@)",
                                  LPFormatDuration(s), LPFormatDuration(e), LPFormatDuration(MAX(0, e - s))];
}

- (void)toggleTrimMode {
    if (_audioOnly || LPIsPhotoURI(_path) || LPIsStreamURL(_path)) return;
    double dur = [self durationSeconds];
    if (!_trimMode && dur < 0.4) { LPToastC("Video is too short to trim"); return; }
    _trimMode = !_trimMode;
    _scrubber.trimMode = _trimMode;
    if (_trimMode) {
        if ([self isCurrentlyPlaying]) [self togglePlay:_playBtn];
        _scrubber.trimStart = 0.0;
        _scrubber.trimEnd = dur;
        [self updateTrimLabel];
        [self showHudTemporarily];
    }
    _scrubber.needsDisplay = YES;
    self.needsLayout = YES;
}

- (void)cancelTrim:(id)sender {
    if (!_trimMode) return;
    _trimMode = NO;
    _scrubber.trimMode = NO;
    _scrubber.needsDisplay = YES;
    self.needsLayout = YES;
}

- (void)saveTrim:(id)sender {
    if (!_trimMode || !_path.length) return;
    double s = _scrubber.trimStart, e = _scrubber.trimEnd;
    NSString *p = _path;
    [self cancelTrim:nil];
    ExecuteLosslessTrim(host, p, s, e);
}

- (void)fitWindowToVideo {
    if (_audioOnly || !self.window || (self.window.styleMask & NSWindowStyleMaskFullScreen)) return;
    CGSize nat = CGSizeZero;
    if (_engine) {
        nat = _engine.videoSize;
    } else if (_avPlayer.currentItem) {
        AVAssetTrack *vt = [_avPlayer.currentItem.asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
        if (vt) {
            CGSize raw = vt.naturalSize;
            CGAffineTransform tr = vt.preferredTransform;
            BOOL rot = (fabs(tr.b) > 0.5 && fabs(tr.c) > 0.5);
            nat = rot ? CGSizeMake(fabs(raw.height), fabs(raw.width)) : CGSizeMake(fabs(raw.width), fabs(raw.height));
        }
    }
    if (nat.width <= 0 || nat.height <= 0) return;
    if (_rotQuarter % 2 == 1) nat = CGSizeMake(nat.height, nat.width);

    NSScreen *scr = self.window.screen ?: NSScreen.mainScreen;
    NSRect vis = scr ? NSInsetRect(scr.visibleFrame, 24, 24) : NSMakeRect(0, 0, 1440, 900);
    CGFloat ar = nat.width / nat.height;
    NSRect curWin = self.window.frame;
    NSRect curContent = [self.window contentRectForFrameRect:curWin];
    CGFloat chromeW = curWin.size.width - curContent.size.width;
    CGFloat chromeH = curWin.size.height - curContent.size.height;
    CGFloat sideW = (!host.sidebar.collapsed && host.table) ? host.table.superview.superview.frame.size.width : 0;
    CGFloat maxVideoW = MAX(480, vis.size.width - chromeW - sideW);
    CGFloat maxVideoH = MAX(320, vis.size.height - chromeH);

    CGFloat curVideoW = MAX(480, curContent.size.width - sideW);
    CGFloat targetW = MIN(maxVideoW, MAX(480, curVideoW));
    CGFloat targetH = targetW / ar;
    if (targetH > maxVideoH) { targetH = maxVideoH; targetW = targetH * ar; }
    if (targetW < 460) { targetW = 460; targetH = targetW / ar; }

    CGFloat newWinW = floor(targetW + sideW + chromeW);
    CGFloat newWinH = floor(targetH + chromeH);
    CGFloat nx = floor(NSMidX(curWin) - newWinW / 2);
    CGFloat ny = floor(NSMidY(curWin) - newWinH / 2);
    nx = MAX(vis.origin.x, MIN(NSMaxX(vis) - newWinW, nx));
    ny = MAX(vis.origin.y, MIN(NSMaxY(vis) - newWinH, ny));
    [self.window setFrame:NSMakeRect(nx, ny, newWinW, newWinH) display:YES animate:YES];
    LPToast([NSString stringWithFormat:@"Fit window · %.0f × %.0f", nat.width, nat.height]);
}

- (void)togglePictureInPicture {
    if (!_pip) { LPToastC("Picture in Picture unavailable"); return; }
    if (_pip.isPictureInPictureActive) [_pip stopPictureInPicture];
    else [_pip startPictureInPicture];
}

- (void)openRoutePickerPopover {
    if (self.hidden && _photoCasting) {
        // Anchor a lightweight picker directly under the top toolbar AirPlay button when casting photos!
        NSButton *airBtn = [self ownerHost].buttons[LPS("airplayCast")];
        if (airBtn && _avPlayer) {
            AVRoutePickerView *pop = [[AVRoutePickerView alloc] initWithFrame:airBtn.bounds];
            pop.delegate = self;
            pop.player = _avPlayer;
            pop.alphaValue = 0.0;
            [airBtn addSubview:pop];
            for (NSView *sub in pop.subviews) {
                if ([sub isKindOfClass:NSButton.class]) { [(NSButton *)sub performClick:nil]; break; }
            }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [pop removeFromSuperview];
            });
            return;
        }
    }
    [self showHudTemporarily];
    self.needsLayout = YES;
    [self layoutSubtreeIfNeeded];
    for (NSView *sub in _routePicker.subviews) {
        if ([sub isKindOfClass:NSButton.class]) { [(NSButton *)sub performClick:nil]; return; }
    }
    LPToastC("Click the AirPlay icon in the player bar to cast");
}

- (void)startHlsStreamAndOpenPicker:(BOOL)openPicker {
    if (_audioOnly || !_path.length || _airplayPreparing) return;
    _airplayPreparing = YES;
    uint64_t gen = ++_airplayGen;
    NSString *srcPath = _path;
    uint64_t prefAudio = _engine ? _engine.activeAudioTrack : _savedAudioTrack;
    uint64_t activeSub = _engine ? _engine.activeSubtitleTrack : _savedSubTrack;
    _savedAudioTrack = prefAudio;
    _savedSubTrack = activeSub;
    NSArray<LPSubCue *> *extSubs = _externalSubs;
    NSString *extName = _externalSubName;
    NSString *extLang = _externalSubLang;
    BOOL extEnabled = _externalSubsEnabled;
    double subDelay = _subDelaySec;
    double cur = (_pendingInitialSeekSec >= 0.0) ? _pendingInitialSeekSec : [self currentSeconds];
    BOOL wasPlaying = _wantsPlay || [self isCurrentlyPlaying];
    NSArray<LPChapter *> *chaps = _chapters;
    NSData *artJpg = _videoArtworkJPEG;
    __weak LPVideoHostView *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        LPHlsServer *srv = [LPHlsServer new];
        BOOL ok = [srv startWithPath:srcPath
                 preferredAudioTrack:prefAudio
                      activeSubTrack:activeSub
                        externalSubs:extSubs
                     externalSubName:extName
                     externalSubLang:extLang
                 externalSubsEnabled:extEnabled
                         subDelaySec:subDelay
                          initialSec:cur
                            chapters:chaps
                         artworkJPEG:artJpg
                       forChromecast:NO];
        dispatch_async(dispatch_get_main_queue(), ^{
            LPVideoHostView *s = weakSelf;
            if (!s || s->_airplayGen != gen || ![s->_path isEqual:srcPath]) {
                [srv stop];
                return;
            }
            s->_airplayPreparing = NO;
            if (!ok || !srv.playlistURL) {
                [srv stop];
                LPToastOnHost([s ownerHost], srv.rejectReason ?: LPS("Use Screen Mirroring for this codec"));
                return;
            }
            if (srv.isLocalhostOnly && openPicker) {
                LPToastCOnHost([s ownerHost], "Connect Mac to Wi-Fi or Ethernet to AirPlay");
            }
            double liveCur = (s->_pendingInitialSeekSec >= 0.0) ? s->_pendingInitialSeekSec : [s currentSeconds];
            BOOL livePlay = s->_wantsPlay || [s isCurrentlyPlaying] || wasPlaying;

            if (s->_avPlayer && !s->_engine) {
                // Keep existing AVPlayer intact and let oldSrv drain gracefully (zero ECONNRESET on Apple TV!).
                LPHlsServer *oldSrv = s->_hlsServer;
                s->_hlsServer = srv;
                [s swapHlsItemURL:srv.playlistURL seekTo:liveCur wantPlay:livePlay openPickerOnReady:openPicker];
                StopHlsServerGracefully(oldSrv);
            } else {
                [s teardownPlayers];
                s->_hlsServer = srv;
                s->_isDemuxed = NO;
                s->_avPlayer = [AVPlayer new];
                s->_avPlayer.allowsExternalPlayback = YES;
                s->_avPlayer.muted = s->_muted;
                s->_avPlayer.volume = MIN(1.0f, s->_volume);
                s->_routePicker.player = s->_avPlayer;
                s->_avLayer = [AVPlayerLayer playerLayerWithPlayer:s->_avPlayer];
                s->_avLayer.frame = s->_videoSurface.bounds;
                s->_avLayer.videoGravity = AVLayerVideoGravityResizeAspect;
                [s->_videoSurface.layer addSublayer:s->_avLayer];
                if (AVPictureInPictureController.isPictureInPictureSupported) {
                    s->_pip = [[AVPictureInPictureController alloc] initWithPlayerLayer:s->_avLayer];
                    s->_pip.delegate = s;
                }
                // Wait for ReadyToPlay BEFORE opening AVRoutePickerView so macOS always presents AirPlay Video!
                [s swapHlsItemURL:srv.playlistURL seekTo:liveCur wantPlay:livePlay openPickerOnReady:openPicker];
            }
            [s applyLayerTransform];
            s.needsLayout = YES;
            [s updateAirPlayCard];
            [s updateUI];
            [s syncNowPlayingInfo];
        });
    });
}

- (void)reloadAirPlaySubtitlesIfNeeded {
    if (_audioOnly || !_path.length || LPIsPhotoURI(_path) || LPIsStreamURL(_path)) return;
    if ([self isChromecastCasting] && _castServer && !_castPhotoMode) {
        [_castServer updateExternalSubs:_externalSubs
                                   name:_externalSubName
                                   lang:_externalSubLang
                                enabled:_externalSubsEnabled
                               delaySec:_subDelaySec];
        NSArray<NSDictionary *> *tracks = [_castServer castSubtitleTracks];
        NSArray<NSNumber *> *activeIDs = _externalSubsEnabled ? [_castServer defaultCastSubtitleTrackIDs] : @[];
        _castTracks = tracks;
        [_castSession loadMediaURL:_castServer.mediaURL
                       contentType:_castServer.mediaContentType
                             isHls:_castServer.isHlsMode
                           isPhoto:NO
                           isAudio:NO
                             title:_path.lastPathComponent.stringByDeletingPathExtension
                          subtitle:nil
                        artworkURL:_castServer.artworkURL
                          duration:[self durationSeconds]
                         startTime:[self currentSeconds]
                          autoplay:_wantsPlay || [self isCurrentlyPlaying]
                      playbackRate:_speed
                            tracks:tracks
                    activeTrackIDs:activeIDs];
        return;
    }
    if (_hlsServer != nil && !_hlsServer.isPhotoMode && _avPlayer) {
        // Update WebVTT tracks IN-PLACE on the exact same HTTP port (zero AirPlay disconnect!).
        NSURL *u = [_hlsServer updateExternalSubs:_externalSubs
                                             name:_externalSubName
                                             lang:_externalSubLang
                                          enabled:_externalSubsEnabled
                                         delaySec:_subDelaySec];
        if (u) {
            [self swapHlsItemURL:u seekTo:[self currentSeconds] wantPlay:_wantsPlay || [self isCurrentlyPlaying] openPickerOnReady:NO];
            return;
        }
    }
    if (_hlsServer != nil || [self isAirPlayCasting]) {
        [self startHlsStreamAndOpenPicker:NO];
    }
}

- (void)triggerAirPlayOrRemux {
    if (!self.playingVideo) return;
    if (_avPlayer && (_avPlayer.currentItem.status == AVPlayerItemStatusFailed ||
                      (_hlsServer && !_hlsServer.isPhotoMode && _hlsServer.lanIP.length && ![_hlsServer.lanIP isEqualToString:FindLANIPv4()]))) {
        [self resetAirPlayConnection:nil];
        return;
    }
    if ([self needsHlsForAirPlay]) {
        [self startHlsStreamAndOpenPicker:YES];
        return;
    }
    if (_avPlayer) {
        [self openRoutePickerPopover];
        return;
    }
}

- (void)cycleABLoop {
    double cur = [self currentSeconds];
    if (_abStart < 0) {
        _abStart = cur; _abEnd = -1.0;
        LPToast([@"Loop A set · " stringByAppendingString:LPFormatDuration(cur)]);
    } else if (_abEnd < 0 && cur > _abStart + 0.2) {
        _abEnd = cur;
        LPToast([NSString stringWithFormat:@"A–B Loop · %@ – %@", LPFormatDuration(_abStart), LPFormatDuration(_abEnd)]);
    } else {
        _abStart = -1.0; _abEnd = -1.0;
        LPToastC("A–B Loop cleared");
    }
    _scrubber.abStart = _abStart;
    _scrubber.abEnd = _abEnd;
    _scrubber.needsDisplay = YES;
}

- (void)cycleAspectRatio {
    if (_audioOnly) return;
    _aspectMode = (_aspectMode + 1) % 5;
    static NSString *const names[5] = {@"Default", @"Fill", @"16:9", @"4:3", @"2.35:1"};
    [self applyLayerTransform];
    LPToast([@"Aspect · " stringByAppendingString:names[_aspectMode]]);
}

- (void)rotatePreview90 {
    if (_audioOnly) return;
    _rotQuarter = (_rotQuarter + 1) % 4;
    [self applyLayerTransform];
    LPToast([NSString stringWithFormat:@"Preview Rotation · %ld°", (long)(_rotQuarter * 90)]);
}

- (void)jumpChapter:(NSInteger)delta {
    if (!_chapters.count) { LPToastC("No chapters"); return; }
    double cur = [self currentSeconds];
    NSInteger idx = 0;
    for (NSInteger i = 0; i < (NSInteger)_chapters.count; i++) {
        if (_chapters[(NSUInteger)i].startSec <= cur + 0.5) idx = i;
    }
    NSInteger target = (delta < 0 && cur - _chapters[(NSUInteger)idx].startSec > 2.5)
        ? idx : MAX(0, MIN((NSInteger)_chapters.count - 1, idx + delta));
    LPChapter *c = _chapters[(NSUInteger)target];
    [self seekTo:c.startSec];
    LPToast([NSString stringWithFormat:@"%@ · %@", c.title, LPFormatDuration(c.startSec)]);
}

- (void)adjustSubtitleDelay:(double)deltaSeconds {
    _subDelaySec += deltaSeconds;
    if (fabs(_subDelaySec) < 0.005) _subDelaySec = 0.0;
    if (_path.length && !_compactMode) SaveSubDelay(_path, _subDelaySec);
    LPToast(LPFmt("Subtitle sync · %+.2fs", _subDelaySec));
    [self updateUI];
    // Live-refresh Apple TV or Chromecast WebVTT segments after 0.45s debounce on the same HTTP port!
    if ([self isChromecastCasting] && _castServer && !_castPhotoMode) {
        [_subSyncTimer invalidate];
        __weak LPVideoHostView *weakSelf = self;
        _subSyncTimer = [NSTimer scheduledTimerWithTimeInterval:0.45 repeats:NO block:^(NSTimer *t) {
            LPVideoHostView *s = weakSelf;
            if (!s || ![s isChromecastCasting] || !s->_castServer) return;
            [s->_castServer updateSubDelaySec:s->_subDelaySec];
            NSArray<NSDictionary *> *tracks = [s->_castServer castSubtitleTracks];
            NSArray<NSNumber *> *activeIDs = s->_castSession.activeTrackIDs;
            s->_castTracks = tracks;
            [s->_castSession loadMediaURL:s->_castServer.mediaURL
                              contentType:s->_castServer.mediaContentType
                                    isHls:s->_castServer.isHlsMode
                                  isPhoto:NO
                                  isAudio:NO
                                    title:s->_path.lastPathComponent.stringByDeletingPathExtension
                                 subtitle:nil
                               artworkURL:s->_castServer.artworkURL
                                 duration:[s durationSeconds]
                                startTime:[s currentSeconds]
                                 autoplay:s->_wantsPlay || [s isCurrentlyPlaying]
                             playbackRate:s->_speed
                                   tracks:tracks
                           activeTrackIDs:activeIDs];
        }];
    } else if (_hlsServer && !_hlsServer.isPhotoMode && _avPlayer) {
        [_subSyncTimer invalidate];
        __weak LPVideoHostView *weakSelf = self;
        _subSyncTimer = [NSTimer scheduledTimerWithTimeInterval:0.45 repeats:NO block:^(NSTimer *t) {
            LPVideoHostView *s = weakSelf;
            if (!s || !s->_hlsServer || !s->_avPlayer) return;
            NSURL *u = [s->_hlsServer updateSubDelaySec:s->_subDelaySec];
            if (u) [s swapHlsItemURL:u seekTo:[s currentSeconds] wantPlay:s->_wantsPlay || [s isCurrentlyPlaying] openPickerOnReady:NO];
        }];
    }
}

- (void)hitSubEarlier:(id)s { [self adjustSubtitleDelay:-0.25]; }
- (void)hitSubLater:(id)s   { [self adjustSubtitleDelay:0.25]; }
- (void)hitSubReset:(id)s   { [self adjustSubtitleDelay:-_subDelaySec]; }

- (void)cycleSubtitleSize {
    _subSizeIdx = (_subSizeIdx + 1) % 3;
    [NSUserDefaults.standardUserDefaults setInteger:_subSizeIdx forKey:LPS("subtitleSizeIdx")];
    [self applySubtitleFont];
    static NSString *const names[3] = {@"Small", @"Medium", @"Large"};
    LPToast([@"Subtitle size · " stringByAppendingString:names[_subSizeIdx]]);
    self.needsLayout = YES;
}

- (void)grabFrame:(id)sender {
    if (_path.length && !_audioOnly) LPGrabVideoFrame(host, _path);
}

- (BOOL)loadSubtitleURL:(NSURL *)url {
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (!data.length) return NO;
    NSArray<LPSubCue *> *cues = ParseSubtitlesFromData(data);
    if (!cues.count) return NO;
    _externalSubs = cues;
    NSString *nm = nil, *lg = nil;
    InferSubLangFromFilename(url.lastPathComponent, &nm, &lg);
    _externalSubName = nm;
    _externalSubLang = lg;
    _externalSubsEnabled = YES;
    self.needsLayout = YES;
    [self updateUI];
    [self reloadAirPlaySubtitlesIfNeeded];
    return YES;
}

- (void)showTracksMenu:(NSButton *)sender {
    NSMenu *menu = [NSMenu new];
    BOOL addedSubHeader = NO;
    if ([self isChromecastCasting] && _castTracks.count > 0) {
        NSMenuItem *sh = [[NSMenuItem alloc] initWithTitle:LPS("Subtitles") action:NULL keyEquivalent:LPS("")];
        sh.enabled = NO; [menu addItem:sh];
        addedSubHeader = YES;
        NSInteger activeTid = _castSession.activeTrackIDs.count ? _castSession.activeTrackIDs.firstObject.integerValue : 0;
        NSMenuItem *off = [[NSMenuItem alloc] initWithTitle:LPS("Off") action:@selector(pickCastSub:) keyEquivalent:LPS("")];
        off.target = self; off.representedObject = @0;
        off.state = (activeTid == 0) ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:off];
        for (NSDictionary *tr in _castTracks) {
            NSNumber *tid = tr[LPS("trackId")];
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:tr[LPS("name")] ?: LPS("Subtitles") action:@selector(pickCastSub:) keyEquivalent:LPS("")];
            it.target = self; it.representedObject = tid;
            it.state = (activeTid == tid.integerValue) ? NSControlStateValueOn : NSControlStateValueOff;
            [menu addItem:it];
        }
    } else if (_engine) {
        if (_engine.audioTracks.count) {
            NSMenuItem *h = [[NSMenuItem alloc] initWithTitle:LPS("Audio Tracks") action:NULL keyEquivalent:LPS("")];
            h.enabled = NO; [menu addItem:h];
            for (LPMediaTrackInfo *a in _engine.audioTracks) {
                NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:a.displayLabel action:@selector(pickAudio:) keyEquivalent:LPS("")];
                it.target = self; it.representedObject = @(a.number);
                it.state = (a.number == _engine.activeAudioTrack) ? NSControlStateValueOn : NSControlStateValueOff;
                [menu addItem:it];
            }
            [menu addItem:NSMenuItem.separatorItem];
        }
        NSMenuItem *sh = [[NSMenuItem alloc] initWithTitle:LPS("Subtitles") action:NULL keyEquivalent:LPS("")];
        sh.enabled = NO; [menu addItem:sh];
        addedSubHeader = YES;
        NSMenuItem *off = [[NSMenuItem alloc] initWithTitle:LPS("Off") action:@selector(pickSub:) keyEquivalent:LPS("")];
        off.target = self; off.representedObject = @0;
        off.state = (!_externalSubsEnabled && _engine.activeSubtitleTrack == 0) ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:off];
        for (LPMediaTrackInfo *s in _engine.subtitleTracks) {
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:s.displayLabel action:@selector(pickSub:) keyEquivalent:LPS("")];
            it.target = self; it.representedObject = @(s.number);
            it.state = (!_externalSubsEnabled && s.number == _engine.activeSubtitleTrack) ? NSControlStateValueOn : NSControlStateValueOff;
            [menu addItem:it];
        }
    } else if (_avPlayer.currentItem) {
        AVAsset *asset = _avPlayer.currentItem.asset;
        AVMediaSelectionGroup *audGroup = [asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicAudible];
        if (audGroup.options.count > 1) {
            NSMenuItem *h = [[NSMenuItem alloc] initWithTitle:LPS("Audio Tracks") action:NULL keyEquivalent:LPS("")];
            h.enabled = NO; [menu addItem:h];
            AVMediaSelectionOption *cur = [_avPlayer.currentItem.currentMediaSelection selectedMediaOptionInMediaSelectionGroup:audGroup];
            for (AVMediaSelectionOption *opt in audGroup.options) {
                NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:opt.displayName action:@selector(pickAVAudio:) keyEquivalent:LPS("")];
                it.target = self; it.representedObject = @[audGroup, opt];
                it.state = [opt isEqual:cur] ? NSControlStateValueOn : NSControlStateValueOff;
                [menu addItem:it];
            }
            [menu addItem:NSMenuItem.separatorItem];
        }
        AVMediaSelectionGroup *legGroup = [asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicLegible];
        if (legGroup.options.count > 0) {
            NSMenuItem *sh = [[NSMenuItem alloc] initWithTitle:LPS("Subtitles") action:NULL keyEquivalent:LPS("")];
            sh.enabled = NO; [menu addItem:sh];
            addedSubHeader = YES;
            AVMediaSelectionOption *cur = [_avPlayer.currentItem.currentMediaSelection selectedMediaOptionInMediaSelectionGroup:legGroup];
            NSMenuItem *off = [[NSMenuItem alloc] initWithTitle:LPS("Off") action:@selector(pickAVSub:) keyEquivalent:LPS("")];
            off.target = self; off.representedObject = @[legGroup];
            off.state = (!cur && !_externalSubsEnabled) ? NSControlStateValueOn : NSControlStateValueOff;
            [menu addItem:off];
            for (AVMediaSelectionOption *opt in legGroup.options) {
                NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:opt.displayName action:@selector(pickAVSub:) keyEquivalent:LPS("")];
                it.target = self; it.representedObject = @[legGroup, opt];
                it.state = [opt isEqual:cur] ? NSControlStateValueOn : NSControlStateValueOff;
                [menu addItem:it];
            }
        }
    }
    if (!addedSubHeader) {
        NSMenuItem *sh = [[NSMenuItem alloc] initWithTitle:LPS("Subtitles") action:NULL keyEquivalent:LPS("")];
        sh.enabled = NO; [menu addItem:sh];
    }
    if (_externalSubs.count && !_hlsServer && ![self isChromecastCasting]) {
        NSString *lbl = _externalSubName.length ? LPFmt("%@ (External)", _externalSubName) : LPS("External Subtitles");
        NSMenuItem *ext = [[NSMenuItem alloc] initWithTitle:lbl action:@selector(toggleExtSubs:) keyEquivalent:LPS("")];
        ext.target = self; ext.state = _externalSubsEnabled ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:ext];
    }
    if (!_audioOnly && _path.length && !LPIsPhotoURI(_path) && !LPIsStreamURL(_path)) {
        if ([NSUserDefaults.standardUserDefaults boolForKey:LPS("onlineSubtitlesEnabled")]) {
            NSMenuItem *autoF = [[NSMenuItem alloc] initWithTitle:LPS("Auto-Fetch Best Subtitle") action:@selector(hitAutoFetchSub:) keyEquivalent:LPS("")];
            autoF.target = self; [menu addItem:autoF];
            NSMenuItem *srch = [[NSMenuItem alloc] initWithTitle:LPS("Search Subtitles Online…") action:@selector(hitSearchSubs:) keyEquivalent:LPS("")];
            srch.target = self; [menu addItem:srch];
        } else {
            NSMenuItem *en = [[NSMenuItem alloc] initWithTitle:LPS("Enable Online Subtitles…") action:@selector(hitSearchSubs:) keyEquivalent:LPS("")];
            en.target = self; [menu addItem:en];
        }
    }
    NSMenuItem *load = [[NSMenuItem alloc] initWithTitle:LPS("Load Subtitle File (.srt / .vtt / .ass)…") action:@selector(openSubtitlePanel:) keyEquivalent:LPS("")];
    load.target = self; [menu addItem:load];

    if (_externalSubs.count || (_engine && _engine.activeSubtitleTrack) || [self hasActiveAVLegibleTrack]) {
        [menu addItem:NSMenuItem.separatorItem];
        NSMenuItem *ear = [[NSMenuItem alloc] initWithTitle:LPS("Subtitle Earlier (−0.25s)  [⇧,]") action:@selector(hitSubEarlier:) keyEquivalent:LPS("")];
        ear.target = self; [menu addItem:ear];
        NSMenuItem *lat = [[NSMenuItem alloc] initWithTitle:LPS("Subtitle Later (+0.25s)  [⇧.]") action:@selector(hitSubLater:) keyEquivalent:LPS("")];
        lat.target = self; [menu addItem:lat];
        if (fabs(_subDelaySec) > 0.01) {
            NSMenuItem *rst = [[NSMenuItem alloc] initWithTitle:LPFmt("Reset Subtitle Sync (%+.2fs → 0.00s)", _subDelaySec) action:@selector(hitSubReset:) keyEquivalent:LPS("")];
            rst.target = self; [menu addItem:rst];
        }
    }

    if (_chapters.count) {
        [menu addItem:NSMenuItem.separatorItem];
        NSMenuItem *ch = [[NSMenuItem alloc] initWithTitle:LPS("Chapters") action:NULL keyEquivalent:LPS("")];
        ch.enabled = NO; [menu addItem:ch];
        for (LPChapter *c in _chapters) {
            NSString *t = LPFmt("%@  ·  %@", LPFormatDuration(c.startSec), c.title);
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:t action:@selector(pickChapter:) keyEquivalent:LPS("")];
            it.target = self; it.representedObject = @(c.startSec);
            [menu addItem:it];
        }
    }
    if (!_audioOnly) {
        [menu addItem:NSMenuItem.separatorItem];
        NSMenuItem *cast = [[NSMenuItem alloc] initWithTitle:LPS("AirPlay to TV…") action:@selector(hitCastRemux:) keyEquivalent:LPS("")];
        cast.target = self; [menu addItem:cast];
        NSMenuItem *gcast = [[NSMenuItem alloc] initWithTitle:LPS("Cast to Chromecast / Google TV…") action:@selector(hitChromecastBtn:) keyEquivalent:LPS("")];
        gcast.target = self; [menu addItem:gcast];
        if ([self hasActiveHlsOrAirPlay]) {
            NSMenuItem *rec = [[NSMenuItem alloc] initWithTitle:LPS("Reconnect AirPlay") action:@selector(hitResetAirPlay:) keyEquivalent:LPS("")];
            rec.target = self; [menu addItem:rec];
        }
    }
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, sender.bounds.size.height + 6) inView:sender];
}

- (void)pickCastSub:(NSMenuItem *)it {
    NSInteger tid = [it.representedObject integerValue];
    if (![self isChromecastCasting]) return;
    [_castSession setActiveTrackIDs:tid > 0 ? @[@(tid)] : @[]];
    [self updateAirPlayCard];
}
- (void)pickAudio:(NSMenuItem *)it {
    uint64_t num = [it.representedObject unsignedLongLongValue];
    [_engine selectAudioTrack:num];
    NSString *lg = [_engine trackWithNumber:num].language;
    if (lg.length && ![lg isEqualToString:LPS("und")])
        [NSUserDefaults.standardUserDefaults setObject:lg forKey:LPS("preferredAudioLang")];
}
- (void)pickSub:(NSMenuItem *)it {
    uint64_t num = [it.representedObject unsignedLongLongValue];
    _externalSubsEnabled = NO;
    [_engine selectSubtitleTrack:num];
    [NSUserDefaults.standardUserDefaults setBool:(num != 0) forKey:LPS("preferredSubsOn")];
    NSString *lg = num ? [_engine trackWithNumber:num].language : nil;
    if (lg.length && ![lg isEqualToString:LPS("und")])
        [NSUserDefaults.standardUserDefaults setObject:lg forKey:LPS("preferredSubLang")];
    [self updateUI];
}
- (void)pickAVAudio:(NSMenuItem *)it {
    NSArray *pair = it.representedObject;
    AVMediaSelectionOption *opt = pair[1];
    [_avPlayer.currentItem selectMediaOption:opt inMediaSelectionGroup:pair[0]];
    if (opt.extendedLanguageTag.length)
        [NSUserDefaults.standardUserDefaults setObject:opt.extendedLanguageTag forKey:LPS("preferredAudioLang")];
}
- (void)pickAVSub:(NSMenuItem *)it {
    NSArray *pair = it.representedObject;
    AVMediaSelectionGroup *g = pair[0];
    AVMediaSelectionOption *opt = (pair.count > 1) ? pair[1] : nil;
    [_avPlayer.currentItem selectMediaOption:opt inMediaSelectionGroup:g];
    if (!opt) _externalSubsEnabled = NO;
    [NSUserDefaults.standardUserDefaults setBool:(opt != nil) forKey:LPS("preferredSubsOn")];
    if (opt.extendedLanguageTag.length)
        [NSUserDefaults.standardUserDefaults setObject:opt.extendedLanguageTag forKey:LPS("preferredSubLang")];
    [self updateAirPlayCard];
    [self updateUI];
}
- (void)pickChapter:(NSMenuItem *)it { [self seekTo:[it.representedObject doubleValue]]; }
- (void)hitCastRemux:(id)s { [self triggerAirPlayOrRemux]; }
- (void)hitResetAirPlay:(id)s { [self resetAirPlayConnection:s]; }
- (void)hitAutoFetchSub:(id)s { [self autoFetchSubtitleSilent:NO]; }
- (void)hitSearchSubs:(id)s { [self presentOnlineSubtitleSearch]; }
- (void)toggleExtSubs:(id)sender {
    _externalSubsEnabled = !_externalSubsEnabled;
    if (_externalSubsEnabled && _engine) [_engine selectSubtitleTrack:0];
    [NSUserDefaults.standardUserDefaults setBool:_externalSubsEnabled forKey:LPS("preferredSubsOn")];
    if (_externalSubsEnabled && _externalSubLang.length)
        [NSUserDefaults.standardUserDefaults setObject:_externalSubLang forKey:LPS("preferredSubLang")];
    self.needsLayout = YES;
    [self updateUI];
    [self reloadAirPlaySubtitlesIfNeeded];
}
- (void)openSubtitlePanel:(id)sender {
    NSOpenPanel *panel = NSOpenPanel.openPanel;
    panel.canChooseFiles = YES; panel.canChooseDirectories = NO; panel.allowsMultipleSelection = NO;
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse resp) {
        if (resp == NSModalResponseOK && panel.URL) {
            if ([self loadSubtitleURL:panel.URL]) LPToast([LPS("Loaded ") stringByAppendingString:panel.URL.lastPathComponent]);
            else LPToastC("Couldn’t parse subtitle file");
        }
    }];
}

- (void)scheduleHudHideAfter:(NSTimeInterval)delay {
    [_hideHudTimer invalidate];
    _hideHudTimer = nil;
    if (_audioOnly || _trimMode || _cursorInHud || _scrubber.dragging || !_frameTextOverlay.hidden) return;
    __weak LPVideoHostView *weakSelf = self;
    _hideHudTimer = [NSTimer scheduledTimerWithTimeInterval:delay repeats:NO block:^(NSTimer *t) {
        LPVideoHostView *s = weakSelf;
        if (!s || s->_audioOnly || s->_trimMode || s->_cursorInHud || s->_scrubber.dragging || !s->_frameTextOverlay.hidden) return;
        if (!s->_compactMode && ![s isCurrentlyPlaying] && s->_cursorInView) return;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.14;
            s->_hud.animator.alphaValue = 0.0;
        } completionHandler:nil];
        [s setCinemaChromeVisible:NO];
        s->_previewCard.hidden = YES;
        if (!s->_subLabel.hidden) s.needsLayout = YES;
        if (!s->_compactMode && s.window && (s.window.styleMask & NSWindowStyleMaskFullScreen) && NSApp.isActive) {
            [NSCursor setHiddenUntilMouseMoves:YES];
        }
    }];
}

- (void)showHudTemporarily {
    [self setCinemaChromeVisible:YES];
    if (_hud.alphaValue < 0.99) {
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.09;
            self->_hud.animator.alphaValue = 1.0;
        } completionHandler:nil];
        if (!_subLabel.hidden) self.needsLayout = YES;
    }
    [self scheduleHudHideAfter:0.85];
}

- (void)mouseEntered:(NSEvent *)event {
    _cursorInView = YES;
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    _cursorInHud = NSPointInRect(pt, NSInsetRect(_hud.frame, -6, -6));
    [self showHudTemporarily];
}

- (void)mouseMoved:(NSEvent *)event {
    _cursorInView = YES;
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    _cursorInHud = NSPointInRect(pt, NSInsetRect(_hud.frame, -6, -6));
    [self showHudTemporarily];
}

- (void)mouseExited:(NSEvent *)event {
    _cursorInView = NO;
    _cursorInHud = NO;
    [self scheduleHudHideAfter:0.10];
}

- (void)magnifyWithEvent:(NSEvent *)event {
    if (!self.playingVideo || _audioOnly) { [super magnifyWithEvent:event]; return; }
    NSPoint pt = [_videoSurface convertPoint:event.locationInWindow fromView:nil];
    [self setZoomLevel:_zoom * (1.0 + event.magnification) anchor:pt announce:YES];
}

- (void)smartMagnifyWithEvent:(NSEvent *)event {
    if (!self.playingVideo || _audioOnly) { [super smartMagnifyWithEvent:event]; return; }
    NSPoint pt = [_videoSurface convertPoint:event.locationInWindow fromView:nil];
    [self setZoomLevel:(_zoom > 1.1 ? 1.0 : 2.5) anchor:pt announce:YES];
}

- (void)mouseDown:(NSEvent *)event {
    [self activateAsMediaFocus];
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    if (NSPointInRect(pt, _hud.frame)) return;
    [_singleClickTimer invalidate]; _singleClickTimer = nil;
    [_hold2xTimer invalidate]; _hold2xTimer = nil;

    if (event.clickCount == 2 && !_audioOnly) {
        if (_compactMode) {
            NSPoint vp = [_videoSurface convertPoint:event.locationInWindow fromView:nil];
            [self setZoomLevel:(_zoom > 1.1 ? 1.0 : 2.5) anchor:vp announce:YES];
        } else {
            [self.window toggleFullScreen:nil];
        }
        return;
    }
    if (event.clickCount == 1 && _zoom > 1.005 && !_audioOnly) {
        _panDragging = YES;
        _panMoved = NO;
        _panStart = pt;
    }
    if (event.clickCount == 1 && [self isCurrentlyPlaying] && !_trimMode && !_compactMode) {
        __weak LPVideoHostView *weakSelf = self;
        _hold2xTimer = [NSTimer scheduledTimerWithTimeInterval:0.28 repeats:NO block:^(NSTimer *t) {
            LPVideoHostView *s = weakSelf;
            if (!s || s->_panMoved || ![s isCurrentlyPlaying]) return;
            s->_holding2x = YES;
            s->_preHoldSpeed = s->_speed;
            float fast = MAX(2.0f, s->_speed);
            if (s->_engine) s->_engine.rate = fast;
            else s->_avPlayer.rate = fast;
            [s flashCenterBadge:@"2×  ▸▸" persistent:YES];
        }];
    }
}

- (void)mouseDragged:(NSEvent *)event {
    if (!_panDragging) return;
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    if (!_panMoved && hypot(pt.x - _panStart.x, pt.y - _panStart.y) > 3.0) {
        _panMoved = YES;
        [_hold2xTimer invalidate]; _hold2xTimer = nil;
        [NSCursor.closedHandCursor push];
    }
    if (_panMoved) {
        _panX += event.deltaX;
        _panY -= event.deltaY;
        [self applyLayerTransform];
    }
}

- (void)mouseUp:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    if (_panDragging) {
        BOOL moved = _panMoved;
        _panDragging = NO;
        _panMoved = NO;
        if (moved) { [NSCursor pop]; return; }
    }
    if (NSPointInRect(pt, _hud.frame)) return;
    [_hold2xTimer invalidate]; _hold2xTimer = nil;
    if (_holding2x) {
        _holding2x = NO;
        float restore = _preHoldSpeed > 0 ? _preHoldSpeed : 1.0f;
        if (_engine) _engine.rate = restore;
        else if (_avPlayer.rate > 0) _avPlayer.rate = restore;
        [self flashCenterBadge:@"" persistent:NO];
        return;
    }
    if (event.clickCount == 1) {
        __weak LPVideoHostView *weakSelf = self;
        _singleClickTimer = [NSTimer scheduledTimerWithTimeInterval:0.22 repeats:NO block:^(NSTimer *t) {
            [weakSelf togglePlay:nil];
        }];
    }
}

- (void)scrollWheel:(NSEvent *)event {
    if (!self.playingVideo) { [super scrollWheel:event]; return; }
    if (!_audioOnly && (event.modifierFlags & NSEventModifierFlagCommand)) {
        CGFloat factor = 1.0 + event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 0.012 : 0.08);
        NSPoint pt = [_videoSurface convertPoint:event.locationInWindow fromView:nil];
        [self setZoomLevel:_zoom * factor anchor:pt announce:YES];
        return;
    }
    if (!_audioOnly && _zoom > 1.005) {
        _panX += event.scrollingDeltaX * (event.hasPreciseScrollingDeltas ? 1.2 : 12.0);
        _panY -= event.scrollingDeltaY * (event.hasPreciseScrollingDeltas ? 1.2 : 12.0);
        [self applyLayerTransform];
        return;
    }
    if (event.momentumPhase != NSEventPhaseNone) return;
    CGFloat dx = event.scrollingDeltaX, dy = event.scrollingDeltaY;
    if (fabs(dx) > fabs(dy) && fabs(dx) > 0.4) {
        // Two-finger horizontal trackpad scrub
        double dir = event.isDirectionInvertedFromDevice ? -1.0 : 1.0;
        double deltaSec = dx * dir * 0.08;
        if (event.phase == NSEventPhaseBegan) _scrollScrubAccum = 0;
        _scrollScrubAccum += deltaSec;
        [self seekTo:[self currentSeconds] + deltaSec];
        NSString *badge = (_scrollScrubAccum >= 0)
            ? [NSString stringWithFormat:@"+%.0fs · %@", fabs(_scrollScrubAccum), LPFormatDuration([self currentSeconds])]
            : [NSString stringWithFormat:@"−%.0fs · %@", fabs(_scrollScrubAccum), LPFormatDuration([self currentSeconds])];
        [self flashCenterBadge:badge persistent:NO];
        [self showHudTemporarily];
    } else if (fabs(dy) > 0.4) {
        // Two-finger vertical trackpad volume (0-200%)
        double dir = event.isDirectionInvertedFromDevice ? 1.0 : -1.0;
        [self applyVolume:_volume + (float)(dy * dir * 0.008) announce:YES];
        [self showHudTemporarily];
    }
}

- (NSMenu *)menuForEvent:(NSEvent *)event {
    if (_compactMode && [self.superview isKindOfClass:LPCompareView.class]) {
        return [self.superview menuForEvent:event];
    }
    return LPContextMenu(_path);
}

- (BOOL)handleKeyEvent:(NSEvent *)event {
    if (!self.playingVideo) return NO;
    NSEventModifierFlags flags = event.modifierFlags & (NSEventModifierFlagShift |
        NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption);
    unsigned short kc = event.keyCode;

    // Inline Trim shortcuts: Esc cancels, Return saves. Esc also closes Live Text overlay or resets video zoom first.
    if (!_frameTextOverlay.hidden && !flags && kc == 53) { [self dismissFrameTextOverlay]; return YES; }
    if (_trimMode && !flags) {
        if (kc == 53) { [self cancelTrim:nil]; return YES; }
        if (kc == 36 || kc == 76) { [self saveTrim:nil]; return YES; }
    }
    if (!flags && kc == 53 && _zoom > 1.005) {
        [self adjustZoom:LPS("fit") amount:0];
        return YES;
    }
    // Space (49) or K (40): play/pause
    if (!flags && (kc == 49 || kc == 40)) { [self togglePlay:nil]; return YES; }
    // Left (123) / Right (124): seek -5s / +5s; Cmd+Left/Right switches prev/next file in folder!
    if (!flags && kc == 123) { [self seekBy:-5.0 announce:YES]; return YES; }
    if (!flags && kc == 124) { [self seekBy:5.0 announce:YES]; return YES; }
    if (flags == NSEventModifierFlagOption && kc == 123) { [self seekBy:-5.0 announce:YES]; return YES; }
    if (flags == NSEventModifierFlagOption && kc == 124) { [self seekBy:5.0 announce:YES]; return YES; }
    if (flags == NSEventModifierFlagCommand && kc == 123) { LPEvent(LPS("previous"), @"", 0); return YES; }
    if (flags == NSEventModifierFlagCommand && kc == 124) { LPEvent(LPS("next"), @"", 0); return YES; }
    // J (38) / L (37): seek -10s / +10s
    if (!flags && kc == 38) { [self seekBy:-10.0 announce:YES]; return YES; }
    if (!flags && kc == 37) { [self seekBy:10.0 announce:YES]; return YES; }
    // Number keys 0-9: jump to 0%..90% of video duration
    if (!flags) {
        static const unsigned short numCodes[10] = {29, 18, 19, 20, 21, 23, 22, 26, 28, 25};
        for (int d = 0; d < 10; d++) {
            if (kc == numCodes[d]) {
                double dur = [self durationSeconds];
                if (dur > 0) {
                    [self seekTo:dur * (d / 10.0)];
                    [self flashCenterBadge:[NSString stringWithFormat:@"%d%% · %@", d * 10, LPFormatDuration(dur * (d / 10.0))] persistent:NO];
                    [self showHudTemporarily];
                }
                return YES;
            }
        }
    }
    // Option+Up (126) / Option+Down (125): volume +/-10% (up to 200% boost);
    // plain Up/Down pass through to folder/sidebar item navigation.
    if (flags == NSEventModifierFlagOption && kc == 126) { [self applyVolume:_volume + 0.10f announce:YES]; return YES; }
    if (flags == NSEventModifierFlagOption && kc == 125) { [self applyVolume:_volume - 0.10f announce:YES]; return YES; }
    // Comma (43) / Period (47): frame-by-frame step (or Shift+, / Shift+. for subtitle sync)
    if (flags == NSEventModifierFlagShift && kc == 43) { [self adjustSubtitleDelay:-0.25]; return YES; }
    if (flags == NSEventModifierFlagShift && kc == 47) { [self adjustSubtitleDelay:0.25]; return YES; }
    if (!flags && kc == 43 && !_audioOnly) {
        if (_engine) [self seekTo:MAX(0, [self currentSeconds] - 1.0/30.0)];
        else { [_avPlayer pause]; [_avPlayer.currentItem stepByCount:-1]; }
        [self updateUI]; return YES;
    }
    if (!flags && kc == 47 && !_audioOnly && !LPIsPhotoURI(_path)) {
        if (_engine) [_engine stepFrameForward];
        else { [_avPlayer pause]; [_avPlayer.currentItem stepByCount:1]; }
        [self updateUI]; return YES;
    }
    // [ (33) / ] (30): speed down/up; Cmd+[ / Cmd+] jump chapter
    if (!flags && kc == 33) { [self applySpeed:_speed <= 0.5f ? 0.25f : _speed - 0.25f announce:YES]; return YES; }
    if (!flags && kc == 30) { [self applySpeed:_speed + 0.25f announce:YES]; return YES; }
    if (flags == NSEventModifierFlagCommand && kc == 33) { [self jumpChapter:-1]; return YES; }
    if (flags == NSEventModifierFlagCommand && kc == 30) { [self jumpChapter:1]; return YES; }
    // M (46): mute, A (0): A-B loop, V (9): aspect ratio
    if (!flags && kc == 46) { [self toggleMute:nil]; return YES; }
    if (!flags && kc == 0)  { [self cycleABLoop]; return YES; }
    if (!flags && kc == 9 && !_audioOnly) { [self cycleAspectRatio]; return YES; }
    return NO;
}

- (CGImageRef)copyCurrentFrameImage {
    if (_audioOnly) return NULL;
    if (_engine) return [_engine copyFrameAtCurrentTime];
    if (_avPlayer.currentItem) {
        AVAsset *asset = _avPlayer.currentItem.asset;
        AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:asset];
        gen.appliesPreferredTrackTransform = YES;
        gen.requestedTimeToleranceBefore = kCMTimeZero;
        gen.requestedTimeToleranceAfter = kCMTimeZero;
        return [gen copyCGImageAtTime:_avPlayer.currentTime actualTime:NULL error:nil];
    }
    return NULL;
}
@end

#pragma mark - Open Network URL Sheet, Grab Frame & Lossless Trim

void LPPresentOpenURLSheet(LPHost *target) {
    NSAlert *alert = [NSAlert new];
    alert.messageText = LPS("Open Network Stream");
    alert.informativeText = @"Enter an HTTP, HTTPS, or HLS (.m3u8) video or audio URL:";
    [alert addButtonWithTitle:LPS("Open")];
    [alert addButtonWithTitle:LPS("Cancel")];
    NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 380, 24)];
    input.placeholderString = LPS("https://example.com/stream.m3u8");
    NSString *clip = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
    if ([clip hasPrefix:LPS("http://")] || [clip hasPrefix:LPS("https://")]) input.stringValue = clip;
    alert.accessoryView = input;
    [alert beginSheetModalForWindow:target.window completionHandler:^(NSModalResponse resp) {
        if (resp != NSAlertFirstButtonReturn) return;
        NSString *raw = [input.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSURL *url = [NSURL URLWithString:raw];
        if (!url || (![url.scheme isEqualToString:LPS("http")] && ![url.scheme isEqualToString:LPS("https")])) {
            LPToastCOnHost(target, "Enter a valid http:// or https:// URL");
            return;
        }
        [target.pane endCrop];
        [target.pane endCompare];
        [target.pane setGridMode:NO];
        target.pane.empty.hidden = YES;
        target.pane.canvas.hidden = NO;
        target.window.title = url.lastPathComponent.length ? url.lastPathComponent : url.host;
        target.window.subtitle = url.host ?: LPS("Network Stream");
        [target.pane.canvas showVideo:url.absoluteString];
    }];
    [target.window makeFirstResponder:input];
}

void LPGrabVideoFrame(LPHost *target, NSString *path) {
    if (!path.length || !LPIsVideoPath(path)) return;
    CGImageRef cg = [target.pane.canvas.videoHost copyCurrentFrameImage];
    if (!cg && !LPIsPhotoURI(path) && !LPIsStreamURL(path)) {
        if (LPIsDemuxedPath(path)) {
            LPImage *th = LPDecodeMKVThumb(path);
            if (th.image) {
                cg = [th.image CGImageForProposedRect:NULL context:nil hints:nil];
                if (cg) CGImageRetain(cg);
            }
        } else {
            AVAssetImageGenerator *gen = [AVAssetImageGenerator assetImageGeneratorWithAsset:
                                          [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil]];
            gen.appliesPreferredTrackTransform = YES;
            cg = [gen copyCGImageAtTime:kCMTimeZero actualTime:NULL error:nil];
        }
    }
    if (!cg) {
        LPToastCOnHost(target, "Couldn’t capture video frame");
        return;
    }
    NSString *name = LPIsPhotoURI(path) ? LPPhotoTitle(path, YES) : path.lastPathComponent;
    NSSavePanel *panel = NSSavePanel.savePanel;
    panel.nameFieldStringValue = [NSString stringWithFormat:@"%@-frame.png", name.stringByDeletingPathExtension];
    if (!LPIsPhotoURI(path) && !LPIsStreamURL(path)) panel.directoryURL = [NSURL fileURLWithPath:path.stringByDeletingLastPathComponent];
    [panel beginSheetModalForWindow:target.window completionHandler:^(NSModalResponse resp) {
        if (resp == NSModalResponseOK && panel.URL) {
            CGImageDestinationRef dest = CGImageDestinationCreateWithURL((__bridge CFURLRef)panel.URL,
                (__bridge CFStringRef)LPS("public.png"), 1, NULL);
            BOOL ok = NO;
            if (dest) {
                CGImageDestinationAddImage(dest, cg, NULL);
                ok = CGImageDestinationFinalize(dest);
                CFRelease(dest);
            }
            if (ok) {
                LPShowExportResultChip(target, panel.URL, [LPS("Saved ") stringByAppendingString:panel.URL.lastPathComponent]);
                [target dispatch:LPS("changed") value:@"" number:0];
            } else {
                LPToastOnHost(target, LPS("Couldn’t save frame"));
            }
        }
        CGImageRelease(cg);
    }];
}
