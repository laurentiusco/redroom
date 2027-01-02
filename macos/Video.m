#import "Window.h"
#import <VideoToolbox/VideoToolbox.h>
#import <AudioToolbox/AudioToolbox.h>
#import <MediaToolbox/MediaToolbox.h>
#import <MediaPlayer/MediaPlayer.h>
#import <CoreMedia/CoreMedia.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <sys/mman.h>
#import <sys/stat.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <ifaddrs.h>
#import <net/if.h>
#import <fcntl.h>
#import <unistd.h>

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
    if (_language.length && ![_language isEqualToString:@"und"]) [parts addObject:_language.uppercaseString];
    if (_codecID.length) {
        NSString *shortCodec = _codecID;
        if ([shortCodec hasPrefix:@"V_"] || [shortCodec hasPrefix:@"A_"] || [shortCodec hasPrefix:@"S_"])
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

    if ([t.codecID isEqualToString:@"V_MPEG4/ISO/AVC"]) {
        if (!hasColorExt && priv.length >= 7) {
            CMVideoFormatDescriptionRef psFmt = CreateH264FormatFromAVCC(priv);
            if (psFmt) return psFmt;
        }
        ctype = kCMVideoCodecType_H264;
        atomKey = @"avcC";
        atomData = priv;
    } else if ([t.codecID isEqualToString:@"V_MPEGH/ISO/HEVC"]) {
        if (!hasColorExt && priv.length >= 23) {
            CMVideoFormatDescriptionRef psFmt = CreateHEVCFormatFromHVCC(priv);
            if (psFmt) return psFmt;
        }
        ctype = kCMVideoCodecType_HEVC;
        atomKey = @"hvcC";
        atomData = priv;
    } else if ([t.codecID isEqualToString:@"V_VP9"]) {
        ctype = kCMVideoCodecType_VP9;
        atomKey = @"vpcC";
        atomData = BuildVPCCAtom(t, firstFrame, firstLen);
    } else if ([t.codecID isEqualToString:@"V_AV1"]) {
        ctype = kCMVideoCodecType_AV1;
        atomKey = @"av1C";
        atomData = priv;
    } else if ([t.codecID isEqualToString:@"V_MPEG2"]) {
        ctype = kCMVideoCodecType_MPEG2Video;
    } else if ([t.codecID isEqualToString:@"V_MJPEG"]) {
        ctype = kCMVideoCodecType_JPEG;
    } else if ([t.codecID isEqualToString:@"V_PRORES"]) {
        const uint8_t *b = priv.bytes;
        ctype = (priv.length >= 4) ? ((CMVideoCodecType)b[0] << 24 | (CMVideoCodecType)b[1] << 16 |
                                      (CMVideoCodecType)b[2] << 8 | (CMVideoCodecType)b[3])
                                   : kCMVideoCodecType_AppleProRes422;
    } else {
        return NULL;
    }

    NSMutableDictionary *ext = [NSMutableDictionary dictionary];
    if (atomKey && atomData.length) {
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
    int32_t w = t.width ? (int32_t)t.width : 1280;
    int32_t h = t.height ? (int32_t)t.height : 720;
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

    if ([t.codecID isEqualToString:@"A_OPUS"]) {
        asbd.mFormatID = kAudioFormatOpus;
        asbd.mSampleRate = 48000.0;
        asbd.mFramesPerPacket = 960;
    } else if ([t.codecID isEqualToString:@"A_VORBIS"]) {
        asbd.mFormatID = 0x766F7262; // 'vorb' (AudioToolbox built-in Vorbis decoder)
        cookie = priv;
    } else if ([t.codecID isEqualToString:@"A_AAC"] || [t.codecID hasPrefix:@"A_AAC/"]) {
        asbd.mFormatID = kAudioFormatMPEG4AAC;
        asbd.mFramesPerPacket = 1024;
        if (priv.length) cookie = BuildESDSFromASC(priv.bytes, priv.length);
    } else if ([t.codecID isEqualToString:@"A_FLAC"]) {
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
    } else if ([t.codecID isEqualToString:@"A_MPEG/L3"]) {
        asbd.mFormatID = kAudioFormatMPEGLayer3;
        asbd.mFramesPerPacket = 1152;
    } else if ([t.codecID isEqualToString:@"A_AC3"]) {
        asbd.mFormatID = kAudioFormatAC3;
        asbd.mFramesPerPacket = 1536;
    } else if ([t.codecID isEqualToString:@"A_EAC3"]) {
        asbd.mFormatID = kAudioFormatEnhancedAC3;
        asbd.mFramesPerPacket = 1536;
    } else if ([t.codecID isEqualToString:@"A_ALAC"]) {
        asbd.mFormatID = kAudioFormatAppleLossless;
        cookie = priv;
    } else if ([t.codecID hasPrefix:@"A_PCM/"]) {
        asbd.mFormatID = kAudioFormatLinearPCM;
        UInt32 bits = t.bitDepth ? t.bitDepth : 16;
        asbd.mBitsPerChannel = bits;
        asbd.mBytesPerFrame = (bits / 8) * asbd.mChannelsPerFrame;
        asbd.mFramesPerPacket = 1;
        asbd.mBytesPerPacket = asbd.mBytesPerFrame;
        if ([t.codecID containsString:@"FLOAT"]) asbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
        else if ([t.codecID containsString:@"BIG"]) asbd.mFormatFlags = kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsBigEndian | kAudioFormatFlagIsPacked;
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
        NSImage *sym = [LPSymbol(@"waveform") imageWithSymbolConfiguration:
                        [NSImageSymbolConfiguration configurationWithPointSize:76 weight:NSFontWeightLight]];
        if (sym) {
            [sym drawInRect:NSMakeRect(66, 92, 108, 86) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:0.9];
        }
        NSString *badge = ext.length ? ext.uppercaseString : @"AUDIO";
        NSDictionary *attrs = @{
            NSFontAttributeName: [NSFont monospacedSystemFontOfSize:18 weight:NSFontWeightBold],
            NSForegroundColorAttributeName: [NSColor colorWithRed:1.0 green:0.42 blue:0.44 alpha:0.92],
        };
        NSSize ts = [badge sizeWithAttributes:attrs];
        [badge drawAtPoint:NSMakePoint(floor((240 - ts.width) / 2), 36) withAttributes:attrs];
        return YES;
    }];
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
        if ([vTrack.codecID isEqualToString:@"V_VP9"] && !vTrack.codecPrivate.length) {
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
        if ([vTrack.codecID isEqualToString:@"V_MJPEG"]) {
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
    return [codecID isEqualToString:@"A_AAC"] || [codecID hasPrefix:@"A_AAC/"] ||
           [codecID isEqualToString:@"A_MPEG/L3"] || [codecID isEqualToString:@"A_AC3"] ||
           [codecID isEqualToString:@"A_EAC3"] || [codecID isEqualToString:@"A_ALAC"];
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
        if ([vTrack.codecID isEqualToString:@"V_VP9"] && !vTrack.codecPrivate.length) {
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
    NSURL *dst = [dir URLByAppendingPathComponent:[stem stringByAppendingString:@".mp4"]];
    for (int n = 2; n < 1000 && [NSFileManager.defaultManager fileExistsAtPath:dst.path]; n++)
        dst = [dir URLByAppendingPathComponent:[NSString stringWithFormat:@"%@ %d.mp4", stem, n]];

    LPToastCOnHost(target, "Remuxing to MP4 losslessly…");
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL ok = LPRemuxFileToMP4Sync(path, dst);
        double elapsed = CFAbsoluteTimeGetCurrent() - t0;
        LPToastAndChangeOnHostMain(target, ok
            ? [NSString stringWithFormat:@"Remuxed %@ in %.1fs", dst.lastPathComponent, elapsed]
            : LPS("Couldn’t remux codec into MP4 container"), ok);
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

// Transcodes one ~6s segment of Opus/FLAC/PCM packets to AAC-LC 48kHz stereo in memory (~6 ms).
static NSArray<NSData *> *TranscodeAudioSliceToAAC(CMAudioFormatDescriptionRef srcFmt,
                                                   const LPHlsRawPkt *pkts, size_t count) {
    if (!srcFmt || !count) return nil;
    const AudioStreamBasicDescription *srcAsbd = CMAudioFormatDescriptionGetStreamBasicDescription(srcFmt);
    if (!srcAsbd) return nil;

    AudioStreamBasicDescription pcmAsbd = {0};
    pcmAsbd.mSampleRate = srcAsbd->mSampleRate > 0 ? srcAsbd->mSampleRate : 48000.0;
    pcmAsbd.mFormatID = kAudioFormatLinearPCM;
    pcmAsbd.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    pcmAsbd.mChannelsPerFrame = srcAsbd->mChannelsPerFrame ? srcAsbd->mChannelsPerFrame : 2;
    pcmAsbd.mBitsPerChannel = 32;
    pcmAsbd.mBytesPerFrame = 4 * pcmAsbd.mChannelsPerFrame;
    pcmAsbd.mFramesPerPacket = 1;
    pcmAsbd.mBytesPerPacket = pcmAsbd.mBytesPerFrame;

    AudioConverterRef dec = NULL;
    if (AudioConverterNew(srcAsbd, &pcmAsbd, &dec) != noErr || !dec) return nil;
    size_t magicLen = 0;
    const void *magic = CMAudioFormatDescriptionGetMagicCookie(srcFmt, &magicLen);
    if (magic && magicLen > 0) AudioConverterSetProperty(dec, kAudioConverterDecompressionMagicCookie, (UInt32)magicLen, magic);

    NSMutableData *pcmBuf = [NSMutableData dataWithCapacity:(NSUInteger)(pcmAsbd.mSampleRate * pcmAsbd.mBytesPerFrame * 7)];
    LPAudioDecFeed df = { pkts, count, 0, {0} };
    uint8_t chunk[32768];
    for (;;) {
        UInt32 outFrames = sizeof(chunk) / pcmAsbd.mBytesPerFrame;
        AudioBufferList abl = { .mNumberBuffers = 1, .mBuffers = {{ .mNumberChannels = pcmAsbd.mChannelsPerFrame, .mDataByteSize = sizeof(chunk), .mData = chunk }} };
        OSStatus st = AudioConverterFillComplexBuffer(dec, AudioDecInputProc, &df, &outFrames, &abl, NULL);
        if (outFrames > 0) [pcmBuf appendBytes:chunk length:outFrames * pcmAsbd.mBytesPerFrame];
        if (st != noErr || outFrames == 0) break;
    }
    AudioConverterDispose(dec);
    if (pcmBuf.length < 1024 * pcmAsbd.mBytesPerFrame) return nil;

    AudioStreamBasicDescription aacAsbd = {0};
    aacAsbd.mSampleRate = 48000.0;
    aacAsbd.mFormatID = kAudioFormatMPEG4AAC;
    aacAsbd.mChannelsPerFrame = 2;
    aacAsbd.mFramesPerPacket = 1024;
    AudioConverterRef enc = NULL;
    if (AudioConverterNew(&pcmAsbd, &aacAsbd, &enc) != noErr || !enc) return nil;
    UInt32 br = 192000;
    AudioConverterSetProperty(enc, kAudioConverterEncodeBitRate, sizeof(br), &br);

    NSMutableArray<NSData *> *aacPkts = [NSMutableArray arrayWithCapacity:320];
    LPAudioEncFeed ef = { pcmBuf.bytes, pcmBuf.length, 0, pcmAsbd.mBytesPerFrame };
    uint8_t outPkt[4096];
    for (;;) {
        UInt32 nPkts = 1;
        AudioBufferList abl = { .mNumberBuffers = 1, .mBuffers = {{ .mNumberChannels = 2, .mDataByteSize = sizeof(outPkt), .mData = outPkt }} };
        AudioStreamPacketDescription outDesc = {0};
        OSStatus st = AudioConverterFillComplexBuffer(enc, AudioEncInputProc, &ef, &nPkts, &abl, &outDesc);
        if (nPkts == 1 && outDesc.mDataByteSize > 0) {
            [aacPkts addObject:[NSData dataWithBytes:outPkt + outDesc.mStartOffset length:outDesc.mDataByteSize]];
        }
        if (st != noErr || nPkts == 0) break;
    }
    AudioConverterDispose(enc);
    return aacPkts.count ? aacPkts : nil;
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

static void SendAllBytes(int fd, const void *buf, size_t len) {
    const uint8_t *p = (const uint8_t *)buf;
    while (len > 0) {
        ssize_t n = send(fd, p, len, 0);
        if (n <= 0) { if (n < 0 && errno == EINTR) continue; break; }
        p += n; len -= (size_t)n;
    }
}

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

LP_DIRECT_MEMBERS
@interface LPHlsServer : NSObject
@property (nonatomic, readonly) NSURL *playlistURL;
@property (nonatomic, readonly) NSString *rejectReason;
- (BOOL)startWithPath:(NSString *)path;
- (void)stop;
- (NSData *)buildSegmentAtIndex:(NSUInteger)idx;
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

    int64_t *_segStartsNs;
    double *_segDursSec;
    NSUInteger _segCount;

    NSData *_initData;
    BOOL _initHasAudio;
    NSData *_masterM3U8;
    NSData *_indexM3U8;
    NSMutableDictionary<NSNumber *, NSData *> *_segCache;
    NSMutableArray<NSNumber *> *_segOrder;

    int _listenFd;
    NSString *_token;
    dispatch_queue_t _muxQueue;
    dispatch_queue_t _acceptQueue;
    _Atomic BOOL _stopped;
}

- (instancetype)init {
    if ((self = [super init])) {
        _fd = -1;
        _listenFd = -1;
        _scratchCap = 2 * 1024 * 1024;
        _scratch = malloc(_scratchCap);
        _segCache = [NSMutableDictionary dictionaryWithCapacity:8];
        _segOrder = [NSMutableArray arrayWithCapacity:8];
        _muxQueue = dispatch_queue_create("app.redroom.hls.mux", DISPATCH_QUEUE_SERIAL);
        _acceptQueue = dispatch_queue_create("app.redroom.hls.accept", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)dealloc {
    [self stop];
    free(_scratch);
    free(_segStartsNs);
    free(_segDursSec);
}

- (NSData *)buildSegmentAtIndex:(NSUInteger)idx {
    if (idx >= _segCount) return nil;
    __block NSData *result = nil;
    dispatch_sync(_muxQueue, ^{
        if (atomic_load(&self->_stopped) || !self->_bytes) return;
        NSNumber *key = @(idx);
        NSData *cached = self->_segCache[key];
        if (cached) { result = cached; return; }

        @autoreleasepool {
            uint64_t demux = redroom_media_open(self->_bytes, self->_fileLen);
            if (!demux) return;
            int64_t startNs = self->_segStartsNs[idx];
            BOOL isLast = (idx + 1 >= self->_segCount);
            int64_t endNs = isLast ? (self->_durNs + 10000000000LL) : self->_segStartsNs[idx + 1];

            int64_t landed = redroom_media_seek(demux, self->_bytes, self->_fileLen, startNs);
            size_t vCap = 256, vCount = 0;
            size_t aCap = 512, aCount = 0;
            LPHlsRawPkt *vPkts = malloc(vCap * sizeof(LPHlsRawPkt));
            LPHlsRawPkt *aPkts = malloc(aCap * sizeof(LPHlsRawPkt));
            NSMutableArray<NSData *> *ownedScratch = [NSMutableArray array];

            LPMkvPacket pkt;
            BOOL sawFirstKey = NO;
            int64_t cutPtsNs = endNs;
            int64_t firstVPtsNs = -1;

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
                    if (!sawFirstKey) {
                        if (!isKey) continue;
                        sawFirstKey = YES;
                        firstVPtsNs = MAX((int64_t)0, pkt.pts_ns);
                    } else if (!isLast && isKey && pkt.pts_ns >= endNs - 20000000LL) {
                        cutPtsNs = pkt.pts_ns;
                        break;
                    }
                    if (vCount >= vCap) { vCap *= 2; vPkts = realloc(vPkts, vCap * sizeof(LPHlsRawPkt)); }
                    vPkts[vCount++] = (LPHlsRawPkt){ keepPtr, (size_t)pkt.length, MAX((int64_t)0, pkt.pts_ns), pkt.duration_ns, isKey };
                } else if (self->_aTrack && self->_aFmt && pkt.track_num == self->_aTrack.number) {
                    int64_t ap = MAX((int64_t)0, pkt.pts_ns);
                    if (ap + 80000000LL < (firstVPtsNs >= 0 ? firstVPtsNs : landed)) continue;
                    if (!isLast && ap >= cutPtsNs) continue;
                    if (aCount >= aCap) { aCap *= 2; aPkts = realloc(aPkts, aCap * sizeof(LPHlsRawPkt)); }
                    aPkts[aCount++] = (LPHlsRawPkt){ keepPtr, (size_t)pkt.length, ap, pkt.duration_ns, YES };
                }
            }

            if (vCount > 0) {
                // Compute monotonic per-segment DTS while keeping exact PTS (zero timeline drift across segments).
                int64_t *vSorted = malloc(vCount * sizeof(int64_t));
                for (size_t i = 0; i < vCount; i++) vSorted[i] = vPkts[i].ptsNs;
                qsort(vSorted, vCount, sizeof(int64_t), CompareI64);
                int64_t maxLagNs = 0;
                for (size_t i = 0; i < vCount; i++) {
                    int64_t lag = vSorted[i] - vPkts[i].ptsNs;
                    if (lag > maxLagNs) maxLagNs = lag;
                }

                // Optional on-the-fly Opus/FLAC/PCM -> AAC-LC transcode for this 6s slice
                NSArray<NSData *> *aacPkts = nil;
                int64_t aacStartNs = aCount > 0 ? aPkts[0].ptsNs : (firstVPtsNs >= 0 ? firstVPtsNs : landed);
                if (self->_transcodeAudio && aCount > 0) {
                    aacPkts = TranscodeAudioSliceToAAC(self->_srcAudioFmt, aPkts, aCount);
                }

                AVAssetWriter *writer = [[AVAssetWriter alloc] initWithContentType:UTTypeMPEG4Movie];
                writer.outputFileTypeProfile = AVFileTypeProfileMPEG4AppleHLS;
                writer.preferredOutputSegmentInterval = kCMTimeIndefinite;
                LPHlsSegCollector *col = [LPHlsSegCollector new];
                writer.delegate = col;

                AVAssetWriterInput *vIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                                                             outputSettings:nil sourceFormatHint:self->_vFmt];
                vIn.expectsMediaDataInRealTime = NO;
                BOOL addedV = [writer canAddInput:vIn];
                if (addedV) [writer addInput:vIn];

                AVAssetWriterInput *aIn = nil;
                BOOL useAudio = self->_aFmt && (self->_transcodeAudio ? (aacPkts.count > 0) : (aCount > 0));
                if (useAudio) {
                    aIn = [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
                                                             outputSettings:nil sourceFormatHint:self->_aFmt];
                    aIn.expectsMediaDataInRealTime = NO;
                    if ([writer canAddInput:aIn]) [writer addInput:aIn]; else aIn = nil;
                }

                if (addedV && [writer startWriting]) {
                    int64_t sessNs = MAX((int64_t)0, vSorted[0] - maxLagNs);
                    if (aIn && aCount > 0 && aPkts[0].ptsNs < sessNs) sessNs = aPkts[0].ptsNs;
                    [writer startSessionAtSourceTime:CMTimeMake((int64_t)llround((double)sessNs * 90000.0 / 1e9), 90000)];

                    size_t vi = 0, ai = 0;
                    size_t aTotal = aIn ? (self->_transcodeAudio ? aacPkts.count : aCount) : 0;
                    BOOL vDone = (vCount == 0), aDone = (aIn == nil || aTotal == 0);
                    int64_t lastVDts90 = -1, lastAPts90 = -1;
                    int64_t aacBase90 = (int64_t)llround((double)aacStartNs * 90000.0 / 1e9);

                    while (writer.status == AVAssetWriterStatusWriting && (!vDone || !aDone)) {
                        BOOL progressed = NO;
                        if (!vDone && vIn.isReadyForMoreMediaData) {
                            int64_t dtsNs = MAX((int64_t)0, vSorted[vi] - maxLagNs);
                            int64_t ptsNs = vPkts[vi].ptsNs;
                            if (ptsNs < dtsNs) ptsNs = dtsNs;
                            int64_t dts90 = (int64_t)llround((double)dtsNs * 90000.0 / 1e9);
                            if (dts90 <= lastVDts90) dts90 = lastVDts90 + 1;
                            lastVDts90 = dts90;
                            int64_t pts90 = (int64_t)llround((double)ptsNs * 90000.0 / 1e9);
                            if (pts90 < dts90) pts90 = dts90;
                            int64_t dur90 = 0;
                            if (vi + 1 < vCount && vSorted[vi + 1] > vSorted[vi])
                                dur90 = (int64_t)llround((double)(vSorted[vi + 1] - vSorted[vi]) * 90000.0 / 1e9);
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
                                pts90 = (int64_t)llround((double)aPkts[ai].ptsNs * 90000.0 / 1e9);
                            }
                            if (pts90 <= lastAPts90) pts90 = lastAPts90 + 1;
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
                        if (!self->_initData && col.headerData.length > 0) {
                            self->_initData = col.headerData;
                            self->_initHasAudio = (aIn != nil);
                        }
                        result = col.mediaData;
                        self->_segCache[key] = result;
                        [self->_segOrder addObject:key];
                        while (self->_segOrder.count > 6) {
                            NSNumber *evict = self->_segOrder.firstObject;
                            [self->_segOrder removeObjectAtIndex:0];
                            [self->_segCache removeObjectForKey:evict];
                        }
                    }
                }
                free(vSorted);
            }
            redroom_media_drop(demux);
            free(vPkts);
            free(aPkts);
        }
    });
    return result;
}

- (void)handleClient:(int)cfd {
    int one = 1;
    setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof(one));
    struct timeval rto = {5, 0}, sto = {15, 0};
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &rto, sizeof(rto));
    setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &sto, sizeof(sto));

    char req[4096];
    ssize_t n = recv(cfd, req, sizeof(req) - 1, 0);
    if (n <= 0) { close(cfd); return; }
    req[n] = '\0';

    BOOL isHead = (strncmp(req, "HEAD ", 5) == 0);
    BOOL isGet  = (strncmp(req, "GET ", 4) == 0);
    if (!isGet && !isHead) {
        const char *r = "HTTP/1.1 405 Method Not Allowed\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
        SendAllBytes(cfd, r, strlen(r));
        close(cfd);
        return;
    }

    const char *pStart = req + (isHead ? 5 : 4);
    const char *pEnd = strchr(pStart, ' ');
    if (!pEnd || pEnd <= pStart) { close(cfd); return; }
    NSString *urlPath = [[NSString alloc] initWithBytes:pStart length:(size_t)(pEnd - pStart) encoding:NSUTF8StringEncoding];
    NSRange qpos = [urlPath rangeOfString:LPS("?")];
    if (qpos.location != NSNotFound) urlPath = [urlPath substringToIndex:qpos.location];

    NSString *prefix = [NSString stringWithFormat:@"/%@/", _token];
    NSData *body = nil;
    const char *ctype = "application/octet-stream";

    if ([urlPath hasPrefix:prefix]) {
        NSString *rel = [urlPath substringFromIndex:prefix.length];
        if ([rel isEqualToString:LPS("master.m3u8")]) {
            body = _masterM3U8; ctype = "application/vnd.apple.mpegurl";
        } else if ([rel isEqualToString:LPS("index.m3u8")]) {
            body = _indexM3U8; ctype = "application/vnd.apple.mpegurl";
        } else if ([rel isEqualToString:LPS("init.mp4")]) {
            if (!_initData) [self buildSegmentAtIndex:0];
            body = _initData; ctype = "video/mp4";
        } else if ([rel hasPrefix:LPS("seg_")] && [rel hasSuffix:LPS(".m4s")]) {
            NSInteger idx = [[rel substringWithRange:NSMakeRange(4, rel.length - 8)] integerValue];
            if (idx >= 0 && (NSUInteger)idx < _segCount) {
                body = [self buildSegmentAtIndex:(NSUInteger)idx];
                ctype = "video/iso.segment";
            }
        }
    }

    if (!body) {
        const char *r = "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
        SendAllBytes(cfd, r, strlen(r));
        close(cfd);
        return;
    }

    size_t total = body.length;
    size_t rStart = 0, rEnd = total > 0 ? (total - 1) : 0;
    BOOL partial = NO;
    const char *rng = strcasestr(req, "\r\nRange: bytes=");
    if (rng && total > 0) {
        rng += 15;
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

    size_t sendLen = total > 0 ? (rEnd - rStart + 1) : 0;
    char hdr[512];
    int hlen;
    if (partial) {
        hlen = snprintf(hdr, sizeof(hdr),
            "HTTP/1.1 206 Partial Content\r\nContent-Type: %s\r\nAccept-Ranges: bytes\r\n"
            "Content-Range: bytes %zu-%zu/%zu\r\nContent-Length: %zu\r\n"
            "Access-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n",
            ctype, rStart, rEnd, total, sendLen);
    } else {
        hlen = snprintf(hdr, sizeof(hdr),
            "HTTP/1.1 200 OK\r\nContent-Type: %s\r\nAccept-Ranges: bytes\r\n"
            "Content-Length: %zu\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n",
            ctype, sendLen);
    }
    SendAllBytes(cfd, hdr, (size_t)hlen);
    if (!isHead && sendLen > 0) SendAllBytes(cfd, (const uint8_t *)body.bytes + rStart, sendLen);
    close(cfd);
}

- (BOOL)startWithPath:(NSString *)path {
    if (!MMapFile(path, &_fd, &_bytes, &_fileLen)) return NO;
    _demux = redroom_media_open(_bytes, _fileLen);
    if (!_demux) { [self stop]; return NO; }

    NSArray<LPMediaTrackInfo *> *tracks = ReadMediaInfo(_demux, _bytes, _fileLen, &_durNs, NULL);
    for (LPMediaTrackInfo *t in tracks) {
        if (t.kind == 1 && (!_vTrack || t.isDefault)) _vTrack = t;
        else if (t.kind == 2 && (!_aTrack || t.isDefault)) _aTrack = t;
    }
    BOOL isAVC  = [_vTrack.codecID isEqualToString:LPS("V_MPEG4/ISO/AVC")];
    BOOL isHEVC = [_vTrack.codecID isEqualToString:LPS("V_MPEGH/ISO/HEVC")];
    if (!_vTrack || (!isAVC && !isHEVC)) {
        _rejectReason = LPS("AirPlay requires H.264 or HEVC — use Screen Mirroring for this codec");
        [self stop];
        return NO;
    }
    _vFmt = CreateVideoFormat(_vTrack, NULL, 0);
    if (!_vFmt) { [self stop]; return NO; }

    if (_aTrack) {
        if (IsMP4PassthroughAudio(_aTrack.codecID)) {
            _aFmt = CreateAudioFormat(_aTrack);
            _transcodeAudio = NO;
        } else {
            _srcAudioFmt = CreateAudioFormat(_aTrack);
            if (_srcAudioFmt) {
                _aFmt = CreateAAC48kStereoFormat();
                _transcodeAudio = (_aFmt != NULL);
            }
        }
    }

    // Build keyframe-aligned ~6s VOD segments instantly from MKV/FLV cues (<1 ms even on 50 GB files).
    uint64_t cueBytes = redroom_media_cues(_demux, NULL, 0);
    NSMutableArray<NSNumber *> *starts = [NSMutableArray array];
    if (cueBytes >= 16) {
        size_t nCues = (size_t)(cueBytes / 8);
        int64_t *rawCues = malloc(nCues * sizeof(int64_t));
        redroom_media_cues(_demux, (uint8_t *)rawCues, cueBytes);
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
    if (!starts.count) [starts addObject:@(0LL)];

    _segCount = starts.count;
    _segStartsNs = malloc(_segCount * sizeof(int64_t));
    _segDursSec  = malloc(_segCount * sizeof(double));
    double maxDur = 6.0;
    for (NSUInteger i = 0; i < _segCount; i++) {
        _segStartsNs[i] = starts[i].longLongValue;
    }
    for (NSUInteger i = 0; i < _segCount; i++) {
        int64_t nextNs = (i + 1 < _segCount) ? _segStartsNs[i + 1] : MAX(_durNs, _segStartsNs[i] + 1000000000LL);
        double d = MAX(0.5, (double)(nextNs - _segStartsNs[i]) / 1e9);
        _segDursSec[i] = d;
        if (d > maxDur) maxDur = d;
    }

    // Pre-generate segment 0 (~15 ms) to capture init.mp4 and verify codec muxing immediately.
    if (![self buildSegmentAtIndex:0] || !_initData.length) {
        _rejectReason = LPS("Couldn’t prepare HLS AirPlay stream — use Screen Mirroring");
        [self stop];
        return NO;
    }

    // Build HLS v7 fMP4 VOD playlists in memory.
    NSMutableString *idxPl = [NSMutableString stringWithCapacity:_segCount * 36 + 256];
    [idxPl appendFormat:@"#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-TARGETDURATION:%d\n"
                         "#EXT-X-MEDIA-SEQUENCE:0\n#EXT-X-PLAYLIST-TYPE:VOD\n"
                         "#EXT-X-INDEPENDENT-SEGMENTS\n#EXT-X-MAP:URI=\"init.mp4\"\n",
                         (int)ceil(maxDur)];
    for (NSUInteger i = 0; i < _segCount; i++) {
        [idxPl appendFormat:@"#EXTINF:%.3f,\nseg_%lu.m4s\n", _segDursSec[i], (unsigned long)i];
    }
    [idxPl appendString:LPS("#EXT-X-ENDLIST\n")];
    _indexM3U8 = [idxPl dataUsingEncoding:NSUTF8StringEncoding];

    NSString *vCodecStr = isHEVC ? LPS("hvc1.1.6.L120.90") : LPS("avc1.640028");
    if (isAVC && _vTrack.codecPrivate.length >= 4) {
        const uint8_t *cp = _vTrack.codecPrivate.bytes;
        vCodecStr = [NSString stringWithFormat:@"avc1.%02x%02x%02x", cp[1], cp[2], cp[3]];
    } else if (isHEVC && _vTrack.codecPrivate.length >= 13) {
        const uint8_t *cp = _vTrack.codecPrivate.bytes;
        unsigned prof = cp[1] & 0x1F;
        unsigned level = cp[12];
        vCodecStr = [NSString stringWithFormat:@"hvc1.%u.4.L%u.B0", prof ?: 1, level ?: 120];
    }
    NSString *aCodecStr = nil;
    if (_aFmt && _initHasAudio) {
        if (!_transcodeAudio && [_aTrack.codecID isEqualToString:LPS("A_AC3")]) aCodecStr = LPS("ac-3");
        else if (!_transcodeAudio && [_aTrack.codecID isEqualToString:LPS("A_EAC3")]) aCodecStr = LPS("ec-3");
        else aCodecStr = LPS("mp4a.40.2");
    }
    NSString *codecs = aCodecStr ? [NSString stringWithFormat:@"%@,%@", vCodecStr, aCodecStr] : vCodecStr;
    double durSec = MAX(1.0, (double)_durNs / 1e9);
    uint64_t bw = (uint64_t)MAX(1000000.0, MIN(80000000.0, ((double)_fileLen * 8.0) / durSec));
    uint32_t rw = _vTrack.displayWidth ?: (_vTrack.width ?: 1920);
    uint32_t rh = _vTrack.displayHeight ?: (_vTrack.height ?: 1080);
    NSString *master = [NSString stringWithFormat:
        @"#EXTM3U\n#EXT-X-VERSION:7\n#EXT-X-INDEPENDENT-SEGMENTS\n"
         "#EXT-X-STREAM-INF:BANDWIDTH=%llu,RESOLUTION=%ux%u,CODECS=\"%@\"\nindex.m3u8\n",
         bw, rw, rh, codecs];
    _masterM3U8 = [master dataUsingEncoding:NSUTF8StringEncoding];

    // Bind local HTTP socket on ephemeral port accessible from LAN AirPlay devices.
    int sfd = socket(AF_INET, SOCK_STREAM, 0);
    if (sfd < 0) { [self stop]; return NO; }
    int yes = 1;
    setsockopt(sfd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    struct sockaddr_in addr = {0};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = 0;
    if (bind(sfd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(sfd, 16) != 0) {
        close(sfd); [self stop]; return NO;
    }
    socklen_t alen = sizeof(addr);
    getsockname(sfd, (struct sockaddr *)&addr, &alen);
    uint16_t port = ntohs(addr.sin_port);
    _listenFd = sfd;
    _token = [NSString stringWithFormat:@"%08x", arc4random()];
    NSString *lanIP = FindLANIPv4();
    _playlistURL = [NSURL URLWithString:[NSString stringWithFormat:@"http://%@:%u/%@/master.m3u8", lanIP, port, _token]];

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

- (void)stop {
    if (atomic_exchange(&_stopped, YES)) return;
    if (_listenFd >= 0) { shutdown(_listenFd, SHUT_RDWR); close(_listenFd); _listenFd = -1; }
    dispatch_sync(_muxQueue, ^{
        [self->_segCache removeAllObjects];
        [self->_segOrder removeAllObjects];
        if (self->_demux) { redroom_media_drop(self->_demux); self->_demux = 0; }
        if (self->_vFmt) { CFRelease(self->_vFmt); self->_vFmt = NULL; }
        if (self->_aFmt) { CFRelease(self->_aFmt); self->_aFmt = NULL; }
        if (self->_srcAudioFmt) { CFRelease(self->_srcAudioFmt); self->_srcAudioFmt = NULL; }
        if (self->_bytes) { munmap((void *)self->_bytes, self->_fileLen); self->_bytes = NULL; self->_fileLen = 0; }
        if (self->_fd >= 0) { close(self->_fd); self->_fd = -1; }
    });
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
    dispatch_queue_t _demuxQueue;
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
        _demuxQueue = dispatch_queue_create("app.redroom.mkv.demux", DISPATCH_QUEUE_SERIAL);
        _embeddedSubs = [NSMutableArray array];
    }
    return self;
}

- (void)dealloc {
    [self close];
    free(_scratch);
}

- (BOOL)openPath:(NSString *)path {
    [self close];
    _path = path;
    _closed = NO;
    if (!MMapFile(path, &_fd, &_bytes, &_fileLen)) return NO;
    _demux = redroom_media_open(_bytes, _fileLen);
    if (!_demux) { [self close]; return NO; }

    int64_t durNs = 0;
    NSArray<LPChapter *> *chaps = nil;
    _allTracks = ReadMediaInfo(_demux, _bytes, _fileLen, &durNs, &chaps);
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
        NSData *vp9Copy = nil;
        if ([_videoTrack.codecID isEqualToString:@"V_VP9"] && !_videoTrack.codecPrivate.length) {
            LPMkvPacket peek;
            while (redroom_media_next(_demux, _bytes, _fileLen, &peek, _scratch, _scratchCap)) {
                const uint8_t *p = PacketPtr(&peek, _bytes, _fileLen, _scratch, _scratchCap);
                if (peek.track_num == _videoTrack.number && peek.length && p) {
                    vp9Copy = [NSData dataWithBytes:p length:MIN((size_t)16, (size_t)peek.length)];
                    firstFrame = vp9Copy.bytes; firstLen = vp9Copy.length;
                    break;
                }
            }
            redroom_media_seek(_demux, _bytes, _fileLen, 0);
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
            NSString *codec = [defAudio.codecID hasPrefix:@"A_"] ? [defAudio.codecID substringFromIndex:2] : defAudio.codecID;
            _audioSummary = [NSString stringWithFormat:@"%@  ·  %.1f kHz  ·  %uch",
                             codec, (defAudio.sampleRate ?: 48000.0) / 1000.0, defAudio.channels ?: 2];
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

- (LPMediaTrackInfo *)trackWithNumber:(uint64_t)num {
    for (LPMediaTrackInfo *t in _allTracks) if (t.number == num) return t;
    return nil;
}

- (void)startPump {
    if (_pumpTimer) { dispatch_source_cancel(_pumpTimer); _pumpTimer = nil; }
    __weak LPMediaEngine *weakSelf = self;
    _pumpTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _demuxQueue);
    dispatch_source_set_timer(_pumpTimer, DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC, 5 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(_pumpTimer, ^{ [weakSelf pumpPackets]; });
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
            BOOL isAss = [st.codecID containsString:@"ASS"] || [st.codecID containsString:@"SSA"];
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
    dispatch_async(_demuxQueue, ^{ [self pumpPackets]; });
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
    dispatch_sync(_demuxQueue, ^{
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
    dispatch_sync(_demuxQueue, ^{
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
    dispatch_sync(_demuxQueue, ^{});
    if (_sync) {
        _sync.rate = 0.0f;
        if (_audio) { [_audio flush]; [_sync removeRenderer:_audio atTime:kCMTimeInvalid completionHandler:nil]; _audio = nil; }
        if (_videoFmt) { [_displayLayer flushAndRemoveImage]; [_sync removeRenderer:_displayLayer atTime:kCMTimeInvalid completionHandler:nil]; }
        _sync = nil;
    }
    if (_videoFmt) { CFRelease(_videoFmt); _videoFmt = NULL; }
    if (_audioFmt) { CFRelease(_audioFmt); _audioFmt = NULL; }
    if (_demux) { redroom_media_drop(_demux); _demux = 0; }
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
    NSMutableDictionary *map = [[ud dictionaryForKey:@"playbackPositions"] mutableCopy] ?: [NSMutableDictionary dictionary];
    if (cur < 5.0 || cur > dur * 0.95) [map removeObjectForKey:path];
    else {
        map[path] = @(cur);
        while (map.count > 200) [map removeObjectForKey:map.allKeys.firstObject];
    }
    [ud setObject:map forKey:@"playbackPositions"];
}

static double LoadResumePosition(NSString *path) {
    if (!path.length || LPIsStreamURL(path)) return 0.0;
    NSNumber *n = [NSUserDefaults.standardUserDefaults dictionaryForKey:@"playbackPositions"][path];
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
    AVFileType ft = (!demuxed && [ext isEqualToString:@"mov"]) ? AVFileTypeQuickTimeMovie : AVFileTypeMPEG4;
    NSString *outExt = (!demuxed && [ext isEqualToString:@"mov"]) ? @"mov" : @"mp4";
    NSString *base = [path.lastPathComponent.stringByDeletingPathExtension stringByAppendingString:@"-trimmed"];
    NSURL *dst = [dir URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", base, outExt]];
    for (int n = 2; n < 1000 && [NSFileManager.defaultManager fileExistsAtPath:dst.path]; n++)
        dst = [dir URLByAppendingPathComponent:[NSString stringWithFormat:@"%@ %d.%@", base, n, outExt]];

    LPToastCOnHost(target, "Trimming video losslessly…");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSURL *inputURL = src;
        NSURL *tempRemux = nil;
        if (demuxed) {
            tempRemux = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"redroom-trim-%@.mp4", NSUUID.UUID.UUIDString]]];
            if (!LPRemuxFileToMP4Sync(path, tempRemux)) {
                [NSFileManager.defaultManager removeItemAtURL:tempRemux error:nil];
                LPToastCOnHostMain(target, "Couldn’t remux codec for lossless trim");
                return;
            }
            inputURL = tempRemux;
        }
        AVURLAsset *asset = [AVURLAsset URLAssetWithURL:inputURL options:nil];
        AVAssetExportSession *exp = [AVAssetExportSession exportSessionWithAsset:asset presetName:AVAssetExportPresetPassthrough];
        if (!exp) {
            if (tempRemux) [NSFileManager.defaultManager removeItemAtURL:tempRemux error:nil];
            LPToastCOnHostMain(target, "Couldn’t trim video");
            return;
        }
        exp.outputURL = dst;
        exp.outputFileType = ft;
        exp.shouldOptimizeForNetworkUse = YES;
        exp.timeRange = CMTimeRangeFromTimeToTime(CMTimeMakeWithSeconds(startSec, 600), CMTimeMakeWithSeconds(endSec, 600));
        [exp exportAsynchronouslyWithCompletionHandler:^{
            if (tempRemux) [NSFileManager.defaultManager removeItemAtURL:tempRemux error:nil];
            BOOL ok = (exp.status == AVAssetExportSessionStatusCompleted);
            LPToastAndChangeOnHostMain(target, ok ? [@"Saved " stringByAppendingString:dst.lastPathComponent] : LPS("Couldn’t trim video"), ok);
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
    dispatch_queue_t _queue;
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
        _queue = dispatch_queue_create("app.redroom.mkv.preview", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)dealloc { [self cleanupSync]; }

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
    if (!vt || [vt.codecID isEqualToString:@"V_MJPEG"]) { [self cleanupSync]; return NO; }
    _vTrackNum = vt.number;
    const uint8_t *firstFrame = NULL; size_t firstLen = 0; NSData *vp9Copy = nil;
    if ([vt.codecID isEqualToString:@"V_VP9"] && !vt.codecPrivate.length) {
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
    dispatch_async(_queue, ^{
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
    dispatch_async(_queue, ^{ [self cleanupSync]; });
}
@end

// Spacious HUD icon button with subtle hover pill and no keyboard focus stealing.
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
@end

// Custom full-width video timeline scrubber with crimson progress, A-B range highlight,
// chapter ticks, instant click-anywhere seek, hover preview callbacks, and inline Trim handles.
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
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _abStart = -1.0; _abEnd = -1.0;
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
        _currentTime = t;
        if (_onSeek) _onSeek(t, dragging);
    }
    if (_onHover && _duration > 0) _onHover(t, x, YES);
    self.needsDisplay = YES;
}
@end

// Custom 0%-200% volume bar with crimson boost segment above 100% and gentle magnetic snap at 100%.
LP_DIRECT_MEMBERS
@interface LPVolumeBar : NSView
@property (nonatomic) float value; // 0.0 .. 2.0
@property (nonatomic, copy) void (^onChange)(float val);
- (void)applyX:(CGFloat)x;
@end

@implementation LPVolumeBar {
    BOOL _hovering;
    BOOL _dragging;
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
    if (fabsf(v - 1.0f) < 0.045f) v = 1.0f; // clean snap back to 100%
    _value = v;
    self.needsDisplay = YES;
    if (_onChange) _onChange(v);
}
- (void)mouseEntered:(NSEvent *)e { _hovering = YES; self.needsDisplay = YES; }
- (void)mouseExited:(NSEvent *)e  { _hovering = NO;  self.needsDisplay = YES; }
- (void)mouseDown:(NSEvent *)e    { _dragging = YES; [self applyX:[self convertPoint:e.locationInWindow fromView:nil].x]; }
- (void)mouseDragged:(NSEvent *)e { [self applyX:[self convertPoint:e.locationInWindow fromView:nil].x]; }
- (void)mouseUp:(NSEvent *)e      { _dragging = NO;  self.needsDisplay = YES; }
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

        _timeLbl = [NSTextField labelWithString:@"0:00"];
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

__weak static LPVideoHostView *activeMediaHost;

LP_DIRECT_MEMBERS
@interface LPVideoHostView () <AVPictureInPictureControllerDelegate>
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
- (void)handlePlaybackEnded;
- (double)durationSeconds;
- (double)currentSeconds;
- (BOOL)isCurrentlyPlaying;
- (void)updateUI;
- (void)seekTo:(double)seconds;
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
@end

@implementation LPVideoHostView {
    NSString *_path;
    BOOL _isDemuxed;
    BOOL _audioOnly;
    AVPlayer *_avPlayer;
    AVPlayerLayer *_avLayer;
    AVAssetImageGenerator *_avPreviewGen;
    LPMkvPreviewGen *_mkvPreviewGen;
    LPBoostCtx *_boostCtx;
    id _avEndObs;
    LPMediaEngine *_engine;
    LPHlsServer *_hlsServer;
    AVPictureInPictureController *_pip;
    NSString *_remuxTempPath;
    BOOL _airplayPreparing;
    uint64_t _airplayGen;

    NSArray<LPChapter *> *_chapters;
    NSArray<LPSubCue *> *_externalSubs;
    BOOL _externalSubsEnabled;
    double _subDelaySec;
    NSInteger _subSizeIdx; // 0=16pt, 1=20pt, 2=26pt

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
    BOOL _holdingSleep;

    NSView *_videoSurface;
    NSView *_audioCard;
    NSImageView *_artView;
    NSTextField *_audioTitle, *_audioSub, *_audioMeta;
    NSTextField *_subLabel;
    NSView *_centerBadge;
    NSTextField *_centerBadgeLabel;
    LPScrubPreviewView *_previewCard;

    NSVisualEffectView *_hud;
    NSTextField *_elapsedLabel;
    LPScrubberView *_scrubber;
    NSButton *_remainBtn;

    // Normal playback row controls
    LPHudButton *_speedBtn;
    LPHudButton *_loopBtn;
    LPHudButton *_tracksBtn;
    LPHudButton *_frameBtn;
    LPHudButton *_trimBtn;
    LPHudButton *_back10Btn;
    LPHudButton *_playBtn;
    LPHudButton *_fwd10Btn;
    LPHudButton *_muteBtn;
    LPVolumeBar *_volBar;
    AVRoutePickerView *_routePicker;
    LPHudButton *_airplayBtn;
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
            LPEvent(@"next", @"", 0);
            return MPRemoteCommandHandlerStatusSuccess;
        }];
        [cc.previousTrackCommand addTargetWithHandler:^MPRemoteCommandHandlerStatus(MPRemoteCommandEvent *e) {
            LPVideoHostView *v = activeMediaHost;
            if (!v || !v.playingVideo) return MPRemoteCommandHandlerStatusNoSuchContent;
            LPEvent(@"previous", @"", 0);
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
        _showRemaining = [NSUserDefaults.standardUserDefaults boolForKey:@"videoShowRemaining"];
        _subSizeIdx = [NSUserDefaults.standardUserDefaults integerForKey:@"subtitleSizeIdx"];
        if (_subSizeIdx < 0 || _subSizeIdx > 2) _subSizeIdx = 1;

        _videoSurface = [[NSView alloc] initWithFrame:self.bounds];
        _videoSurface.wantsLayer = YES;
        _videoSurface.layer.masksToBounds = YES;
        _videoSurface.layer.backgroundColor = NSColor.blackColor.CGColor;
        [self addSubview:_videoSurface];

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

        // Floating hover preview card above scrubber
        _previewCard = [[LPScrubPreviewView alloc] initWithFrame:NSMakeRect(0, 0, 172, 116)];
        _previewCard.hidden = YES;
        [self addSubview:_previewCard];

        // Frosted two-tier macOS HUD
        _hud = [[NSVisualEffectView alloc] initWithFrame:NSZeroRect];
        _hud.material = NSVisualEffectMaterialHUDWindow;
        _hud.blendingMode = NSVisualEffectBlendingModeWithinWindow;
        _hud.state = NSVisualEffectStateActive;
        _hud.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        _hud.wantsLayer = YES;
        _hud.layer.cornerRadius = 16;
        _hud.layer.masksToBounds = YES;
        _hud.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.15].CGColor;
        _hud.layer.borderWidth = 1;

        _elapsedLabel = [NSTextField labelWithString:@"0:00"];
        _elapsedLabel.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightMedium];
        _elapsedLabel.textColor = [NSColor colorWithWhite:1 alpha:0.88];
        _elapsedLabel.alignment = NSTextAlignmentLeft;
        [_hud addSubview:_elapsedLabel];

        _scrubber = [LPScrubberView new];
        __weak LPVideoHostView *weakSelf = self;
        _scrubber.onSeek = ^(double sec, BOOL dragging) {
            LPVideoHostView *s = weakSelf;
            if (!s) return;
            [s seekTo:sec];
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

        _remainBtn = [NSButton buttonWithTitle:@"0:00" target:self action:@selector(toggleRemainingTime:)];
        _remainBtn.bordered = NO;
        _remainBtn.refusesFirstResponder = YES;
        _remainBtn.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightMedium];
        _remainBtn.contentTintColor = [NSColor colorWithWhite:1 alpha:0.78];
        _remainBtn.alignment = NSTextAlignmentRight;
        _remainBtn.toolTip = @"Click to toggle total / remaining time";
        [_hud addSubview:_remainBtn];

        LPHudButton *(^mkBtn)(NSString *, CGFloat, NSString *, SEL) = ^LPHudButton *(NSString *sym, CGFloat pt, NSString *tip, SEL sel) {
            LPHudButton *b = [[LPHudButton alloc] initWithFrame:NSMakeRect(0, 0, 32, 30)];
            b.image = LPSymbol(sym);
            b.symbolConfiguration = [NSImageSymbolConfiguration configurationWithPointSize:pt weight:NSFontWeightMedium];
            b.contentTintColor = NSColor.whiteColor;
            b.target = self;
            b.action = sel;
            b.toolTip = tip;
            [b setAccessibilityLabel:tip];
            [_hud addSubview:b];
            return b;
        };

        _speedBtn = [[LPHudButton alloc] initWithFrame:NSMakeRect(0, 0, 38, 30)];
        _speedBtn.title = @"1×";
        _speedBtn.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightSemibold];
        _speedBtn.contentTintColor = NSColor.whiteColor;
        _speedBtn.target = self;
        _speedBtn.action = @selector(cycleSpeed:);
        _speedBtn.toolTip = @"Playback speed ([ / ])";
        [_hud addSubview:_speedBtn];

        _loopBtn   = mkBtn(@"repeat", 13.5, @"Loop playback", @selector(toggleLoop:));
        _loopBtn.contentTintColor = NSColor.secondaryLabelColor;
        _tracksBtn = mkBtn(@"captions.bubble", 14.0, @"Audio, Subtitles & Chapters", @selector(showTracksMenu:));
        _frameBtn  = mkBtn(@"camera.aperture", 14.0, @"Save current frame", @selector(grabFrame:));
        _trimBtn   = mkBtn(@"scissors", 14.0, @"Trim Video (⌘T)", @selector(hitTrim:));

        _back10Btn = mkBtn(@"gobackward.10", 15.0, @"Back 10s (J)", @selector(hitBack10:));
        _playBtn   = mkBtn(@"pause.fill", 19.0, @"Play / Pause (Space / K)", @selector(togglePlay:));
        _fwd10Btn  = mkBtn(@"goforward.10", 15.0, @"Forward 10s (L)", @selector(hitFwd10:));

        _muteBtn = mkBtn(@"speaker.wave.2.fill", 14.0, @"Mute (M)", @selector(toggleMute:));
        _volBar = [LPVolumeBar new];
        _volBar.toolTip = LPS("Volume (up to 200% boost, ⌥↑ / ⌥↓)");
        _volBar.onChange = ^(float v) { [weakSelf applyVolume:v announce:NO]; };
        [_hud addSubview:_volBar];

        _routePicker = [[AVRoutePickerView alloc] initWithFrame:NSMakeRect(0, 0, 28, 28)];
        _routePicker.routePickerButtonBordered = NO;
        [_routePicker setRoutePickerButtonColor:NSColor.whiteColor forState:AVRoutePickerViewButtonStateNormal];
        [_routePicker setRoutePickerButtonColor:NSColor.controlAccentColor forState:AVRoutePickerViewButtonStateActive];
        _routePicker.toolTip = @"AirPlay / Cast";
        [_hud addSubview:_routePicker];

        _airplayBtn = mkBtn(@"airplayvideo", 14.0, @"AirPlay / Cast", @selector(hitCastRemux:));
        _airplayBtn.hidden = YES;

        _fsBtn = mkBtn(@"arrow.up.left.and.arrow.down.right", 13.5, @"Full Screen (F)", @selector(toggleFullScreenBtn:));

        // Inline Trim controls (shown in bottom row when _trimMode == YES)
        _trimInfoLabel = [NSTextField labelWithString:@""];
        _trimInfoLabel.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
        _trimInfoLabel.textColor = [NSColor colorWithRed:0.98 green:0.78 blue:0.25 alpha:1.0];
        _trimInfoLabel.hidden = YES;
        [_hud addSubview:_trimInfoLabel];

        _trimCancelBtn = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancelTrim:)];
        _trimCancelBtn.controlSize = NSControlSizeSmall;
        _trimCancelBtn.refusesFirstResponder = YES;
        _trimCancelBtn.toolTip = LPS("Cancel trim (Esc)");
        _trimCancelBtn.hidden = YES;
        [_hud addSubview:_trimCancelBtn];

        _trimSaveBtn = [NSButton buttonWithTitle:@"Save Trim" target:self action:@selector(saveTrim:)];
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

- (void)dealloc { [self stop]; }

- (BOOL)playingVideo { return _path.length > 0 && !self.hidden; }
- (BOOL)isAudioOnly { return _audioOnly; }
- (NSString *)currentPath { return _path; }

- (void)setSleepPrevented:(BOOL)prevent {
    BOOL want = prevent && !_audioOnly;
    if (want == _holdingSleep) return;
    if (want) {
        if (IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep, kIOPMAssertionLevelOn,
                                        CFSTR("Redroom video playback"), &_sleepAssertion) == kIOReturnSuccess)
            _holdingSleep = YES;
    } else {
        IOPMAssertionRelease(_sleepAssertion);
        _holdingSleep = NO;
    }
}

- (void)applySubtitleFont {
    static const CGFloat sizes[3] = {16.0, 21.0, 27.0};
    _subLabel.font = [NSFont systemFontOfSize:sizes[MIN(2, MAX(0, _subSizeIdx))] weight:NSFontWeightSemibold];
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
    NSString *lbl = (_zoom <= 1.005) ? @"Fit" : [NSString stringWithFormat:@"%.0f%%", _zoom * 100.0];
    owner.buttons[@"zoom"].title = lbl;
}

- (void)setZoomLevel:(CGFloat)newZoom anchor:(NSPoint)anchor announce:(BOOL)announce {
    if (_audioOnly || !self.playingVideo) return;
    CGFloat clamped = MAX(1.0, MIN(8.0, newZoom));
    if (clamped <= 1.005) {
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

- (void)adjustZoom:(NSString *)command amount:(double)amount {
    if (_audioOnly || !self.playingVideo) return;
    NSRect b = _videoSurface.bounds;
    NSPoint center = NSMakePoint(NSMidX(b), NSMidY(b));
    if ([command isEqual:@"fit"]) {
        [self setZoomLevel:1.0 anchor:center announce:YES];
    } else if ([command isEqual:@"zoomIn"]) {
        [self setZoomLevel:_zoom * 1.35 anchor:center announce:YES];
    } else if ([command isEqual:@"zoomOut"]) {
        [self setZoomLevel:_zoom / 1.35 anchor:center announce:YES];
    } else if ([command isEqual:@"100"]) {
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
    } else if ([command isEqual:@"percent"] && amount > 0) {
        [self setZoomLevel:MAX(1.0, amount / 100.0) anchor:center announce:YES];
    } else if ([command isEqual:@"toggle"]) {
        [self setZoomLevel:(_zoom > 1.1 ? 1.0 : 2.5) anchor:center announce:YES];
    }
}

- (void)setPlaybackPlaying:(BOOL)playing {
    if (!self.playingVideo) return;
    if (playing) {
        if (_engine) [_engine play];
        else _avPlayer.rate = _speed;
    } else {
        if (_engine) [_engine pause];
        else [_avPlayer pause];
    }
    [self updateUI];
}

- (void)setMutedState:(BOOL)muted {
    _muted = muted;
    if (_engine) _engine.muted = _muted;
    if (_avPlayer) _avPlayer.muted = _muted;
    _muteBtn.image = LPSymbol(_muted ? @"speaker.slash.fill" : @"speaker.wave.2.fill");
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
    [self applyLayerTransform];

    if (!_audioCard.hidden) {
        CGFloat cw = MIN(420, b.size.width - 40), ch = 340;
        _audioCard.frame = NSMakeRect(floor(NSMidX(b) - cw / 2), floor(NSMidY(b) - ch / 2 + 34), cw, ch);
        _artView.frame = NSMakeRect(floor((cw - 220) / 2), ch - 224, 220, 220);
        _audioTitle.frame = NSMakeRect(0, 76, cw, 24);
        _audioSub.frame = NSMakeRect(0, 52, cw, 18);
        _audioMeta.frame = NSMakeRect(0, 28, cw, 16);
    }

    // Two-tier frosted HUD pill (76pt tall; adapts compactly for side-by-side tiles)
    BOOL compact = _compactMode || b.size.width < 520;
    CGFloat hw = compact ? MIN(440, MAX(190, b.size.width - 20)) : MIN(720, MAX(508, b.size.width - 40));
    CGFloat hudY = _compactMode ? 48 : 18;
    _hud.frame = NSMakeRect(floor(NSMidX(b) - hw / 2), hudY, hw, 76);

    // Top row: elapsed | full-width scrubber | clickable total/remaining
    _elapsedLabel.frame = NSMakeRect(12, 48, 48, 16);
    _remainBtn.frame = NSMakeRect(hw - 66, 47, 54, 18);
    _scrubber.frame = NSMakeRect(60, 44, MAX(40, hw - 128), 24);

    // Bottom row: normal playback vs inline trim vs compact tile
    BOOL trimming = _trimMode && !compact;
    BOOL canTrim = !_audioOnly && !LPIsPhotoURI(_path) && !LPIsStreamURL(_path);
    _speedBtn.hidden = trimming || compact;
    _loopBtn.hidden = trimming || compact;
    _tracksBtn.hidden = trimming || compact;
    _frameBtn.hidden = trimming || compact || _audioOnly;
    _trimBtn.hidden = trimming || compact || !canTrim;
    _back10Btn.hidden = trimming || compact;
    _fwd10Btn.hidden = trimming || compact;
    _muteBtn.hidden = trimming;
    _volBar.hidden = trimming || (hw < 240);
    BOOL useDemuxCastBtn = _isDemuxed && !_audioOnly && (_avPlayer == nil);
    _routePicker.hidden = trimming || compact || useDemuxCastBtn;
    _airplayBtn.hidden = trimming || compact || !useDemuxCastBtn;
    _fsBtn.hidden = trimming || _compactMode || _audioOnly;
    _trimInfoLabel.hidden = !trimming;
    _trimCancelBtn.hidden = !trimming;
    _trimSaveBtn.hidden = !trimming;

    if (trimming) {
        _playBtn.frame = NSMakeRect(12, 7, 36, 32);
        _trimSaveBtn.frame = NSMakeRect(hw - 94, 11, 82, 24);
        _trimCancelBtn.frame = NSMakeRect(hw - 166, 11, 66, 24);
        _trimInfoLabel.frame = NSMakeRect(54, 14, MAX(80, hw - 226), 18);
    } else if (compact) {
        _playBtn.frame = NSMakeRect(10, 6, 36, 34);
        CGFloat rx = hw - 10;
        if (!_fsBtn.hidden) { rx -= 30; _fsBtn.frame = NSMakeRect(rx, 8, 30, 30); rx -= 2; }
        if (!_volBar.hidden) { rx -= 64; _volBar.frame = NSMakeRect(rx, 12, 60, 22); rx -= 4; }
        rx -= 32; _muteBtn.frame = NSMakeRect(rx, 8, 32, 30);
    } else {
        // Left cluster
        CGFloat lx = 12;
        _speedBtn.frame = NSMakeRect(lx, 8, 38, 30); lx += 40;
        _loopBtn.frame = NSMakeRect(lx, 8, 32, 30); lx += 34;
        _tracksBtn.frame = NSMakeRect(lx, 8, 32, 30); lx += 34;
        if (!_frameBtn.hidden) { _frameBtn.frame = NSMakeRect(lx, 8, 32, 30); lx += 34; }
        if (!_trimBtn.hidden)  { _trimBtn.frame = NSMakeRect(lx, 8, 32, 30); }

        // Center transport cluster
        CGFloat cx = floor(hw / 2);
        _playBtn.frame = NSMakeRect(cx - 19, 6, 38, 34);
        _back10Btn.frame = NSMakeRect(cx - 57, 8, 34, 30);
        _fwd10Btn.frame = NSMakeRect(cx + 23, 8, 34, 30);

        // Right audio, AirPlay & Full Screen cluster
        CGFloat rx = hw - 12;
        if (!_fsBtn.hidden) { rx -= 32; _fsBtn.frame = NSMakeRect(rx, 8, 32, 30); rx -= 2; }
        rx -= 28;
        _routePicker.frame = NSMakeRect(rx, 9, 28, 28);
        _airplayBtn.frame = NSMakeRect(rx - 2, 8, 32, 30);
        rx -= 4;
        rx -= 74; _volBar.frame = NSMakeRect(rx, 12, 74, 22); rx -= 4;
        rx -= 32; _muteBtn.frame = NSMakeRect(rx, 8, 32, 30);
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
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    NSString *title = _audioTitle.stringValue.length ? _audioTitle.stringValue
                    : (LPIsStreamURL(_path) ? _path : _path.lastPathComponent.stringByDeletingPathExtension);
    info[MPMediaItemPropertyTitle] = title;
    if (_audioOnly && _audioSub.stringValue.length) info[MPMediaItemPropertyArtist] = _audioSub.stringValue;
    if (dur > 0) info[MPMediaItemPropertyPlaybackDuration] = @(dur);
    info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = @(cur);
    info[MPNowPlayingInfoPropertyPlaybackRate] = @(playing ? _speed : 0.0f);
    if (_artView.image && _audioOnly) {
        NSImage *art = _artView.image;
        info[MPMediaItemPropertyArtwork] = [[MPMediaItemArtwork alloc] initWithBoundsSize:art.size requestHandler:^NSImage *(CGSize sz) { return art; }];
    }
    center.nowPlayingInfo = info;
    center.playbackState = playing ? MPNowPlayingPlaybackStatePlaying : MPNowPlayingPlaybackStatePaused;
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
    _artView.image = art ?: RenderAudioGlyphImage(path.pathExtension);
    _audioTitle.stringValue = title;
    if (artist.length && album.length) _audioSub.stringValue = [NSString stringWithFormat:@"%@  ·  %@", artist, album];
    else _audioSub.stringValue = artist.length ? artist : (album.length ? album : @"Audio");
    _audioMeta.stringValue = _engine.audioSummary ?: path.pathExtension.uppercaseString;
    self.needsLayout = YES;
}

- (void)attachBoostMixToItem:(AVPlayerItem *)item {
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

- (void)autoDiscoverSubtitlesForPath:(NSString *)path {
    if (LPIsPhotoURI(path) || LPIsStreamURL(path) || _audioOnly) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *stem = path.stringByDeletingPathExtension;
    NSString *dir = path.stringByDeletingLastPathComponent;
    NSString *baseName = stem.lastPathComponent;
    // 1. Exact sibling match (.srt, .vtt, .ass)
    for (NSString *ext in @[@"srt", @"vtt", @"ass"]) {
        NSString *cand = [stem stringByAppendingPathExtension:ext];
        if ([fm fileExistsAtPath:cand] && [self loadSubtitleURL:[NSURL fileURLWithPath:cand]]) return;
    }
    // 2. Sibling Subs/ or Subtitles/ folder match
    for (NSString *subDirName in @[@"Subs", @"Subtitles", @"subs", @"subtitles"]) {
        NSString *subDir = [dir stringByAppendingPathComponent:subDirName];
        for (NSString *ext in @[@"srt", @"vtt", @"ass"]) {
            NSString *cand = [[subDir stringByAppendingPathComponent:baseName] stringByAppendingPathExtension:ext];
            if ([fm fileExistsAtPath:cand] && [self loadSubtitleURL:[NSURL fileURLWithPath:cand]]) return;
        }
        NSArray<NSString *> *entries = [fm contentsOfDirectoryAtPath:subDir error:nil];
        for (NSString *f in entries) {
            NSString *e = f.pathExtension.lowercaseString;
            if (([e isEqual:@"srt"] || [e isEqual:@"vtt"] || [e isEqual:@"ass"]) &&
                [f.lowercaseString containsString:@"eng"]) {
                if ([self loadSubtitleURL:[NSURL fileURLWithPath:[subDir stringByAppendingPathComponent:f]]]) return;
            }
        }
    }
}

- (void)openStreamURL:(NSURL *)url {
    if (!url) return;
    [self openPath:url.absoluteString];
}

- (void)openPath:(NSString *)path {
    [self stop];
    _path = path;
    if (!_compactMode) activeMediaHost = self;
    _isDemuxed = LPIsDemuxedPath(path);
    _audioOnly = LPIsAudioPath(path);
    _chapters = @[];
    _scrubber.chapters = @[];
    _scrubber.abStart = -1.0; _scrubber.abEnd = -1.0;
    _scrubber.trimMode = NO;
    _trimMode = NO;
    _externalSubs = nil;
    _externalSubsEnabled = NO;
    _subDelaySec = 0.0;
    _abStart = -1.0; _abEnd = -1.0;
    _aspectMode = 0; _rotQuarter = 0;
    _zoom = 1.0; _panX = 0; _panY = 0;
    _speed = 1.0f;
    _holding2x = NO;
    if (_startMuted) _muted = YES;
    _muteBtn.image = LPSymbol(_muted ? @"speaker.slash.fill" : @"speaker.wave.2.fill");
    _speedBtn.title = @"1×";
    _subLabel.hidden = YES;
    _audioCard.hidden = YES;
    _previewCard.hidden = YES;
    _lastPreviewThumb = nil;
    _lastPreviewReqSec = -999.0;
    _volBar.value = _volume;

    if (!_compactMode) [self autoDiscoverSubtitlesForPath:path];

    double resumeSec = _compactMode ? 0.0 : LoadResumePosition(path);

    if (_isDemuxed) {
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
            }
            _routePicker.player = nil;
            if (resumeSec > 5.0 && _engine.duration > 60.0 && resumeSec < _engine.duration * 0.95) {
                [_engine seekToSeconds:resumeSec];
                LPToast([@"Resumed at " stringByAppendingString:LPFormatDuration(resumeSec)]);
            }
            [_engine play];
            [self setSleepPrevented:YES];
        } else {
            _engine = nil;
            LPToastC("Unsupported container or codec");
        }
    } else {
        _avPlayer = [AVPlayer new];
        _avPlayer.muted = _muted;
        _avPlayer.volume = MIN(1.0f, _volume);
        _avPlayer.allowsExternalPlayback = YES;
        _routePicker.player = _avPlayer;

        if (!_audioOnly) {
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
            [s attachBoostMixToItem:item];
            [s->_avPlayer replaceCurrentItemWithPlayerItem:item];
            if (s->_audioOnly) {
                [s setupAudioCardForPath:path asset:item.asset];
            } else {
                [s loadAVChaptersFromAsset:item.asset];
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
                [s->_avPlayer seekToTime:CMTimeMakeWithSeconds(resumeSec, 600)];
                LPToast([@"Resumed at " stringByAppendingString:LPFormatDuration(resumeSec)]);
            }
            s->_avPlayer.rate = s->_speed;
            [s setSleepPrevented:YES];
            [s syncNowPlayingInfo];
        };
        if (LPIsStreamURL(path)) attachItem([AVPlayerItem playerItemWithURL:[NSURL URLWithString:path]]);
        else if (LPIsPhotoURI(path)) LPPhotoRequestPlayerItem(path, attachItem);
        else attachItem([AVPlayerItem playerItemWithURL:[NSURL fileURLWithPath:path]]);
    }

    [self syncNowPlayingInfo];
    if (_compactMode) _hud.alphaValue = 0.0;
    else { _hud.alphaValue = 1.0; [self scheduleHudHideAfter:0.85]; }
    __weak LPVideoHostView *weakSelf = self;
    _uiTimer = [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) {
        [weakSelf updateUI];
    }];
    self.needsLayout = YES;
}

- (void)handlePlaybackEnded {
    if (_loop) {
        [self seekTo:0];
        if (_engine) [_engine play]; else _avPlayer.rate = _speed;
        return;
    }
    if (!_compactMode && _path.length) SaveResumePosition(_path, 0, [self durationSeconds]);
    [self setSleepPrevented:NO];
    [self syncNowPlayingInfo];
    if (!_compactMode && [NSUserDefaults.standardUserDefaults boolForKey:@"autoPlayNext"]) {
        LPHost *owner = [self ownerHost];
        if (owner) [owner dispatch:@"next" value:@"" number:0];
    }
}

- (void)teardownPlayers {
    _airplayPreparing = NO;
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
    if (_remuxTempPath) { [NSFileManager.defaultManager removeItemAtPath:_remuxTempPath error:nil]; _remuxTempPath = nil; }
}

- (void)stop {
    _airplayGen++;
    if (!_compactMode && _path.length) SaveResumePosition(_path, [self currentSeconds], [self durationSeconds]);
    [self setSleepPrevented:NO];
    [_uiTimer invalidate]; _uiTimer = nil;
    [_hideHudTimer invalidate]; _hideHudTimer = nil;
    [_singleClickTimer invalidate]; _singleClickTimer = nil;
    [_hold2xTimer invalidate]; _hold2xTimer = nil;
    [_badgeTimer invalidate]; _badgeTimer = nil;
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
    _path = nil;
}

- (double)durationSeconds {
    if (_engine) return _engine.duration;
    CMTime d = _avPlayer.currentItem.duration;
    double sec = CMTIME_IS_NUMERIC(d) ? CMTimeGetSeconds(d) : 0.0;
    return isfinite(sec) && sec > 0 ? sec : 0.0;
}

- (double)currentSeconds {
    if (_engine) return [_engine currentTime];
    CMTime t = _avPlayer.currentTime;
    double sec = CMTIME_IS_NUMERIC(t) ? CMTimeGetSeconds(t) : 0.0;
    return isfinite(sec) && sec >= 0 ? sec : 0.0;
}

- (BOOL)isCurrentlyPlaying {
    return _engine ? [_engine isPlaying] : (_avPlayer.rate > 0.0f);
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
    _playBtn.image = LPSymbol(playing ? @"pause.fill" : @"play.fill");
    NSString *playTip = LPS(playing ? "Pause (Space / K)" : "Play (Space / K)");
    if (![_playBtn.toolTip isEqualToString:playTip]) _playBtn.toolTip = playTip;
    NSString *muteTip = LPS(_muted ? "Unmute (M)" : "Mute (M)");
    if (![_muteBtn.toolTip isEqualToString:muteTip]) _muteBtn.toolTip = muteTip;
    NSString *loopTip = LPS(_loop ? "Loop playback: On" : "Loop playback: Off");
    if (![_loopBtn.toolTip isEqualToString:loopTip]) _loopBtn.toolTip = loopTip;
    if (!_fsBtn.hidden) {
        BOOL inFS = (self.window && (self.window.styleMask & NSWindowStyleMaskFullScreen));
        _fsBtn.image = LPSymbol(inFS ? @"arrow.down.right.and.arrow.up.left" : @"arrow.up.left.and.arrow.down.right");
        NSString *fsTip = LPS(inFS ? "Exit Full Screen (F)" : "Full Screen (F)");
        if (![_fsBtn.toolTip isEqualToString:fsTip]) _fsBtn.toolTip = fsTip;
    }
    [self setSleepPrevented:playing];

    // Refresh Now Playing periodically (~every 1s)
    static int npTick = 0;
    if ((++npTick % 10) == 0 && activeMediaHost == self) [self syncNowPlayingInfo];

    // Subtitle lookup with sync delay offset
    int64_t ms = (int64_t)((cur - _subDelaySec) * 1000.0);
    NSString *subText = @"";
    if (_externalSubsEnabled && _externalSubs.count) {
        for (LPSubCue *c in _externalSubs) {
            if (ms >= c.startMs && ms <= c.endMs) { subText = c.text; break; }
            if (c.startMs > ms) break;
        }
    } else if (_engine && _engine.activeSubtitleTrack) {
        subText = [_engine embeddedSubtitleAtMs:ms];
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
    [NSUserDefaults.standardUserDefaults setBool:_showRemaining forKey:@"videoShowRemaining"];
    [self updateUI];
}

- (void)togglePlay:(id)sender {
    activeMediaHost = self;
    BOOL wasPlaying = [self isCurrentlyPlaying];
    if (wasPlaying) {
        if (_engine) [_engine pause]; else [_avPlayer pause];
        if (_path.length) SaveResumePosition(_path, [self currentSeconds], [self durationSeconds]);
    } else {
        double cur = [self currentSeconds], dur = [self durationSeconds];
        if (dur > 0 && cur >= dur - 0.15) [self seekTo:0];
        if (_engine) [_engine play]; else _avPlayer.rate = _speed;
    }
    [self updateUI];
    [self syncNowPlayingInfo];
    if (_compactMode) _hud.alphaValue = 0.0;
    else if (wasPlaying) [self showHudTemporarily];
    else [self scheduleHudHideAfter:0.45];
    if (!sender) [self flashCenterBadge:wasPlaying ? @"Paused" : @"Playing" persistent:NO];
}

- (void)seekTo:(double)seconds {
    double dur = [self durationSeconds];
    double target = dur > 0 ? MAX(0, MIN(dur, seconds)) : MAX(0, seconds);
    if (_engine) [_engine seekToSeconds:target];
    else [_avPlayer seekToTime:CMTimeMakeWithSeconds(target, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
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
    if (_engine) { _engine.muted = _muted; _engine.volume = _volume; }
    if (_avPlayer) {
        _avPlayer.muted = _muted;
        _avPlayer.volume = MIN(1.0f, _volume);
        if (_boostCtx) atomic_store(&_boostCtx->gain, MAX(1.0f, _volume));
    }
    NSString *sym = (_muted || _volume < 0.01f) ? @"speaker.slash.fill"
                  : (_volume > 1.05f ? @"speaker.wave.3.fill" : @"speaker.wave.2.fill");
    _muteBtn.image = LPSymbol(sym);
    _muteBtn.contentTintColor = (_volume > 1.05f) ? [NSColor colorWithRed:1.0 green:0.35 blue:0.40 alpha:1.0] : NSColor.whiteColor;
    if (announce) {
        [self flashCenterBadge:[NSString stringWithFormat:@"Volume %ld%%%@",
                                (long)llround(_volume * 100), _volume > 1.05f ? @" Boost" : @""] persistent:NO];
    }
}

- (void)applySpeed:(float)next announce:(BOOL)announce {
    _speed = MAX(0.25f, MIN(4.0f, next));
    _speedBtn.title = (fabsf(_speed - roundf(_speed)) < 0.01f)
        ? [NSString stringWithFormat:@"%.0f×", _speed]
        : [NSString stringWithFormat:@"%.2g×", _speed];
    if (_engine) _engine.rate = _speed;
    else if (_avPlayer.rate > 0) _avPlayer.rate = _speed;
    [self syncNowPlayingInfo];
    if (announce) [self flashCenterBadge:[@"Speed " stringByAppendingString:_speedBtn.title] persistent:NO];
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
    _loopBtn.contentTintColor = _loop ? [NSColor colorWithRed:1.0 green:0.35 blue:0.40 alpha:1.0] : NSColor.secondaryLabelColor;
    LPToast(_loop ? @"Loop on" : @"Loop off");
}

- (void)toggleMute:(id)sender {
    _muted = !_muted;
    if (_engine) _engine.muted = _muted;
    else _avPlayer.muted = _muted;
    _muteBtn.image = LPSymbol(_muted ? @"speaker.slash.fill" : @"speaker.wave.2.fill");
    [self flashCenterBadge:_muted ? @"Muted" : @"Unmuted" persistent:NO];
}

- (void)toggleFullScreenBtn:(id)sender {
    [self.window toggleFullScreen:nil];
}

- (void)hitTrim:(id)sender { [self toggleTrimMode]; }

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
    [self showHudTemporarily];
    self.needsLayout = YES;
    [self layoutSubtreeIfNeeded];
    for (NSView *sub in _routePicker.subviews) {
        if ([sub isKindOfClass:NSButton.class]) { [(NSButton *)sub performClick:nil]; return; }
    }
    LPToastC("Click the AirPlay icon in the player bar to cast");
}

- (void)triggerAirPlayOrRemux {
    if (!self.playingVideo) return;
    if (_avPlayer) {
        [self openRoutePickerPopover];
        return;
    }
    if (_engine && !_audioOnly && _path.length) {
        if (_airplayPreparing) return;
        _airplayPreparing = YES;
        uint64_t gen = ++_airplayGen;
        NSString *srcPath = _path;
        __weak LPVideoHostView *weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            LPHlsServer *srv = [LPHlsServer new];
            BOOL ok = [srv startWithPath:srcPath];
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
                BOOL wasPlaying = [s isCurrentlyPlaying];
                double cur = [s currentSeconds];
                [s teardownPlayers];
                s->_hlsServer = srv;
                s->_isDemuxed = NO;
                AVPlayerItem *item = [AVPlayerItem playerItemWithURL:srv.playlistURL];
                s->_avPlayer = [AVPlayer playerWithPlayerItem:item];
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
                s->_avEndObs = [NSNotificationCenter.defaultCenter addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                                                                               object:item queue:NSOperationQueue.mainQueue
                                                                           usingBlock:^(NSNotification *n) {
                    [weakSelf handlePlaybackEnded];
                }];
                if (cur > 0.2) [s->_avPlayer seekToTime:CMTimeMakeWithSeconds(cur, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
                s->_avPlayer.rate = wasPlaying ? s->_speed : 0.0f;
                [s applyLayerTransform];
                s.needsLayout = YES;
                [s updateUI];
                [s syncNowPlayingInfo];
                [s openRoutePickerPopover];
            });
        });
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
    LPToast([NSString stringWithFormat:@"Subtitle sync · %+.2fs", _subDelaySec]);
    [self updateUI];
}

- (void)cycleSubtitleSize {
    _subSizeIdx = (_subSizeIdx + 1) % 3;
    [NSUserDefaults.standardUserDefaults setInteger:_subSizeIdx forKey:@"subtitleSizeIdx"];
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
    _externalSubsEnabled = YES;
    [self updateUI];
    return YES;
}

- (void)showTracksMenu:(NSButton *)sender {
    NSMenu *menu = [NSMenu new];
    if (_engine) {
        if (_engine.audioTracks.count) {
            NSMenuItem *h = [[NSMenuItem alloc] initWithTitle:@"Audio Tracks" action:NULL keyEquivalent:@""];
            h.enabled = NO; [menu addItem:h];
            for (LPMediaTrackInfo *a in _engine.audioTracks) {
                NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:a.displayLabel action:@selector(pickAudio:) keyEquivalent:@""];
                it.target = self; it.representedObject = @(a.number);
                it.state = (a.number == _engine.activeAudioTrack) ? NSControlStateValueOn : NSControlStateValueOff;
                [menu addItem:it];
            }
            [menu addItem:NSMenuItem.separatorItem];
        }
        NSMenuItem *sh = [[NSMenuItem alloc] initWithTitle:@"Subtitles" action:NULL keyEquivalent:@""];
        sh.enabled = NO; [menu addItem:sh];
        NSMenuItem *off = [[NSMenuItem alloc] initWithTitle:@"Off" action:@selector(pickSub:) keyEquivalent:@""];
        off.target = self; off.representedObject = @0;
        off.state = (!_externalSubsEnabled && _engine.activeSubtitleTrack == 0) ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:off];
        for (LPMediaTrackInfo *s in _engine.subtitleTracks) {
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:s.displayLabel action:@selector(pickSub:) keyEquivalent:@""];
            it.target = self; it.representedObject = @(s.number);
            it.state = (!_externalSubsEnabled && s.number == _engine.activeSubtitleTrack) ? NSControlStateValueOn : NSControlStateValueOff;
            [menu addItem:it];
        }
    } else if (_avPlayer.currentItem) {
        AVAsset *asset = _avPlayer.currentItem.asset;
        AVMediaSelectionGroup *audGroup = [asset mediaSelectionGroupForMediaCharacteristic:AVMediaCharacteristicAudible];
        if (audGroup.options.count > 1) {
            NSMenuItem *h = [[NSMenuItem alloc] initWithTitle:@"Audio Tracks" action:NULL keyEquivalent:@""];
            h.enabled = NO; [menu addItem:h];
            AVMediaSelectionOption *cur = [_avPlayer.currentItem.currentMediaSelection selectedMediaOptionInMediaSelectionGroup:audGroup];
            for (AVMediaSelectionOption *opt in audGroup.options) {
                NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:opt.displayName action:@selector(pickAVAudio:) keyEquivalent:@""];
                it.target = self; it.representedObject = @[audGroup, opt];
                it.state = [opt isEqual:cur] ? NSControlStateValueOn : NSControlStateValueOff;
                [menu addItem:it];
            }
            [menu addItem:NSMenuItem.separatorItem];
        }
    }
    if (_externalSubs.count) {
        NSMenuItem *ext = [[NSMenuItem alloc] initWithTitle:@"External Subtitles" action:@selector(toggleExtSubs:) keyEquivalent:@""];
        ext.target = self; ext.state = _externalSubsEnabled ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:ext];
    }
    NSMenuItem *load = [[NSMenuItem alloc] initWithTitle:@"Load Subtitle File (.srt / .vtt / .ass)…" action:@selector(openSubtitlePanel:) keyEquivalent:@""];
    load.target = self; [menu addItem:load];

    if (_chapters.count) {
        [menu addItem:NSMenuItem.separatorItem];
        NSMenuItem *ch = [[NSMenuItem alloc] initWithTitle:@"Chapters" action:NULL keyEquivalent:@""];
        ch.enabled = NO; [menu addItem:ch];
        for (LPChapter *c in _chapters) {
            NSString *t = [NSString stringWithFormat:@"%@  ·  %@", LPFormatDuration(c.startSec), c.title];
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:t action:@selector(pickChapter:) keyEquivalent:@""];
            it.target = self; it.representedObject = @(c.startSec);
            [menu addItem:it];
        }
    }
    if (_engine && !_audioOnly) {
        [menu addItem:NSMenuItem.separatorItem];
        NSMenuItem *cast = [[NSMenuItem alloc] initWithTitle:@"AirPlay via Instant MP4 Remux…" action:@selector(hitCastRemux:) keyEquivalent:@""];
        cast.target = self; [menu addItem:cast];
    }
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, sender.bounds.size.height + 6) inView:sender];
}

- (void)pickAudio:(NSMenuItem *)it { [_engine selectAudioTrack:[it.representedObject unsignedLongLongValue]]; }
- (void)pickSub:(NSMenuItem *)it { _externalSubsEnabled = NO; [_engine selectSubtitleTrack:[it.representedObject unsignedLongLongValue]]; [self updateUI]; }
- (void)pickAVAudio:(NSMenuItem *)it { NSArray *pair = it.representedObject; [_avPlayer.currentItem selectMediaOption:pair[1] inMediaSelectionGroup:pair[0]]; }
- (void)pickChapter:(NSMenuItem *)it { [self seekTo:[it.representedObject doubleValue]]; }
- (void)hitCastRemux:(id)s { [self triggerAirPlayOrRemux]; }
- (void)toggleExtSubs:(id)sender { _externalSubsEnabled = !_externalSubsEnabled; if (_externalSubsEnabled && _engine) [_engine selectSubtitleTrack:0]; [self updateUI]; }
- (void)openSubtitlePanel:(id)sender {
    NSOpenPanel *panel = NSOpenPanel.openPanel;
    panel.canChooseFiles = YES; panel.canChooseDirectories = NO; panel.allowsMultipleSelection = NO;
    [panel beginSheetModalForWindow:self.window completionHandler:^(NSModalResponse resp) {
        if (resp == NSModalResponseOK && panel.URL) {
            if ([self loadSubtitleURL:panel.URL]) LPToast([@"Loaded " stringByAppendingString:panel.URL.lastPathComponent]);
            else LPToastC("Couldn’t parse subtitle file");
        }
    }];
}

- (void)scheduleHudHideAfter:(NSTimeInterval)delay {
    [_hideHudTimer invalidate];
    _hideHudTimer = nil;
    if (_audioOnly || _trimMode || _cursorInHud || _scrubber.dragging) return;
    __weak LPVideoHostView *weakSelf = self;
    _hideHudTimer = [NSTimer scheduledTimerWithTimeInterval:delay repeats:NO block:^(NSTimer *t) {
        LPVideoHostView *s = weakSelf;
        if (!s || s->_audioOnly || s->_trimMode || s->_cursorInHud || s->_scrubber.dragging) return;
        if (!s->_compactMode && ![s isCurrentlyPlaying] && s->_cursorInView) return;
        [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
            ctx.duration = 0.14;
            s->_hud.animator.alphaValue = 0.0;
        } completionHandler:nil];
        s->_previewCard.hidden = YES;
        if (!s->_subLabel.hidden) s.needsLayout = YES;
        if (!s->_compactMode && s.window && (s.window.styleMask & NSWindowStyleMaskFullScreen) && NSApp.isActive) {
            [NSCursor setHiddenUntilMouseMoves:YES];
        }
    }];
}

- (void)showHudTemporarily {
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

    // Inline Trim shortcuts: Esc cancels, Return saves. Esc also resets video zoom first.
    if (_trimMode && !flags) {
        if (kc == 53) { [self cancelTrim:nil]; return YES; }
        if (kc == 36 || kc == 76) { [self saveTrim:nil]; return YES; }
    }
    if (!flags && kc == 53 && _zoom > 1.005) {
        [self adjustZoom:@"fit" amount:0];
        return YES;
    }
    // Space (49) or K (40): play/pause
    if (!flags && (kc == 49 || kc == 40)) { [self togglePlay:nil]; return YES; }
    // Left (123) / Right (124): seek -5s / +5s; Cmd+Left/Right switches prev/next file in folder!
    if (!flags && kc == 123) { [self seekBy:-5.0 announce:YES]; return YES; }
    if (!flags && kc == 124) { [self seekBy:5.0 announce:YES]; return YES; }
    if (flags == NSEventModifierFlagOption && kc == 123) { [self seekBy:-5.0 announce:YES]; return YES; }
    if (flags == NSEventModifierFlagOption && kc == 124) { [self seekBy:5.0 announce:YES]; return YES; }
    if (flags == NSEventModifierFlagCommand && kc == 123) { LPEvent(@"previous", @"", 0); return YES; }
    if (flags == NSEventModifierFlagCommand && kc == 124) { LPEvent(@"next", @"", 0); return YES; }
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
    alert.messageText = @"Open Network Stream";
    alert.informativeText = @"Enter an HTTP, HTTPS, or HLS (.m3u8) video or audio URL:";
    [alert addButtonWithTitle:@"Open"];
    [alert addButtonWithTitle:@"Cancel"];
    NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 380, 24)];
    input.placeholderString = @"https://example.com/stream.m3u8";
    NSString *clip = [NSPasteboard.generalPasteboard stringForType:NSPasteboardTypeString];
    if ([clip hasPrefix:@"http://"] || [clip hasPrefix:@"https://"]) input.stringValue = clip;
    alert.accessoryView = input;
    [alert beginSheetModalForWindow:target.window completionHandler:^(NSModalResponse resp) {
        if (resp != NSAlertFirstButtonReturn) return;
        NSString *raw = [input.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSURL *url = [NSURL URLWithString:raw];
        if (!url || (![url.scheme isEqualToString:@"http"] && ![url.scheme isEqualToString:@"https"])) {
            LPToastCOnHost(target, "Enter a valid http:// or https:// URL");
            return;
        }
        [target.pane endCrop];
        [target.pane endCompare];
        [target.pane setGridMode:NO];
        target.pane.empty.hidden = YES;
        target.pane.canvas.hidden = NO;
        target.window.title = url.lastPathComponent.length ? url.lastPathComponent : url.host;
        target.window.subtitle = url.host ?: @"Network Stream";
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
                (__bridge CFStringRef)@"public.png", 1, NULL);
            BOOL ok = NO;
            if (dest) {
                CGImageDestinationAddImage(dest, cg, NULL);
                ok = CGImageDestinationFinalize(dest);
                CFRelease(dest);
            }
            LPToastOnHost(target, ok ? [@"Saved " stringByAppendingString:panel.URL.lastPathComponent] : LPS("Couldn’t save frame"));
            if (ok) [target dispatch:@"changed" value:@"" number:0];
        }
        CGImageRelease(cg);
    }];
}
