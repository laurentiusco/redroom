#import "Window.h"
#import <VideoToolbox/VideoToolbox.h>
#import <AudioToolbox/AudioToolbox.h>
#import <MediaToolbox/MediaToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <IOKit/pwr_mgt/IOPMLib.h>
#import <sys/mman.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>

#pragma mark - Blood Unified Demuxer Models & Format Descriptions

@interface LPMediaTrackInfo : NSObject
@property uint64_t number;
@property uint8_t kind; // 1=video, 2=audio, 17=subtitle
@property BOOL isDefault;
@property uint32_t width, height, displayWidth, displayHeight;
@property uint32_t channels, bitDepth;
@property double sampleRate;
@property uint64_t codecDelayNs, defaultDurationNs;
@property uint32_t colorPrimaries, colorTransfer, colorMatrix, colorRange;
@property NSData *codecPrivate;
@property NSString *codecID, *language, *name;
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

@interface LPChapter : NSObject
@property double startSec;
@property NSString *title;
@end
@implementation LPChapter
@end

@interface LPSubCue : NSObject
@property int64_t startMs;
@property int64_t endMs;
@property NSString *text;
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
            BOOL eof = NO;
            LPMkvPacket pkt;
            size_t vIdx = 0;
            int64_t lastVDts90 = -1;
            int64_t lastAPts90 = -1;

            while (writer.status == AVAssetWriterStatusWriting) {
                BOOL progressed = NO;
                while (vIn && vHead < vBufs.count && vIn.isReadyForMoreMediaData) {
                    CMSampleBufferRef sb = (__bridge CMSampleBufferRef)vBufs[vHead++];
                    [vIn appendSampleBuffer:sb];
                    progressed = YES;
                }
                if (vHead > 0 && vHead == vBufs.count) { [vBufs removeAllObjects]; vHead = 0; }

                while (aIn && aHead < aBufs.count && aIn.isReadyForMoreMediaData) {
                    CMSampleBufferRef sb = (__bridge CMSampleBufferRef)aBufs[aHead++];
                    [aIn appendSampleBuffer:sb];
                    progressed = YES;
                }
                if (aHead > 0 && aHead == aBufs.count) { [aBufs removeAllObjects]; aHead = 0; }

                if (eof && vHead == vBufs.count && aHead == aBufs.count) break;

                BOOL wantMore = (!eof) && (
                    (vIn && vHead == vBufs.count && vIn.isReadyForMoreMediaData) ||
                    (aIn && aHead == aBufs.count && aIn.isReadyForMoreMediaData)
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
            [vIn markAsFinished];
            [aIn markAsFinished];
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

    LPRunOnHost(target, ^BOOL { LPToast(@"Remuxing to MP4 losslessly…"); return YES; });
    CFAbsoluteTime t0 = CFAbsoluteTimeGetCurrent();
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL ok = LPRemuxFileToMP4Sync(path, dst);
        double elapsed = CFAbsoluteTimeGetCurrent() - t0;
        dispatch_async(dispatch_get_main_queue(), ^{
            LPRunOnHost(target, ^BOOL {
                if (ok) {
                    LPToast([NSString stringWithFormat:@"Remuxed %@ in %.1fs", dst.lastPathComponent, elapsed]);
                    [target dispatch:@"changed" value:@"" number:0];
                } else {
                    LPToast(@"Couldn’t remux codec into MP4 container");
                }
                return YES;
            });
        });
    });
}

#pragma mark - Blood-Demuxed Unified Hardware Engine (MKV / WebM / TS / AVI / FLV / Ogg)

@interface LPMediaEngine : NSObject <AVPictureInPictureSampleBufferPlaybackDelegate>
@property (readonly) AVSampleBufferDisplayLayer *displayLayer;
@property (readonly) double duration;
@property (readonly) BOOL hasVideo;
@property (readonly) NSArray<LPMediaTrackInfo *> *audioTracks;
@property (readonly) NSArray<LPMediaTrackInfo *> *subtitleTracks;
@property (readonly) NSArray<LPChapter *> *chapters;
@property (readonly) NSString *audioSummary;
@property uint64_t activeAudioTrack;
@property uint64_t activeSubtitleTrack;
@property BOOL loop;
@property float rate;
@property float volume;
@property BOOL muted;
@property (copy) void (^onEOF)(void);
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
    int64_t targetAheadNs = (int64_t)((cur + 2.2) * 1e9);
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
    _sync.rate = _rate;
}
- (void)pause {
    if (_closed || !_sync) return;
    _playing = NO;
    _sync.rate = 0.0f;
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
    if (_audio) _audio.muted = muted;
}

- (void)seekToSeconds:(double)seconds {
    if (_closed || !_demux) return;
    double clamped = _duration > 0 ? MAX(0.0, MIN(_duration, seconds)) : MAX(0.0, seconds);
    int64_t targetNs = (int64_t)(clamped * 1e9);
    BOOL wasPlaying = _playing;
    _sync.rate = 0.0f;
    dispatch_sync(_demuxQueue, ^{
        int64_t landedNs = redroom_media_seek(self->_demux, self->_bytes, self->_fileLen, targetNs);
        self->_eof = NO; self->_eofSignaled = NO;
        self->_lastPtsNs = landedNs;
        @synchronized (self->_embeddedSubs) { [self->_embeddedSubs removeAllObjects]; }
        if (self->_videoFmt) [self->_displayLayer flush];
        [self->_audio flush];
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

#pragma mark - Unified Pro Video & Audio Host View (AirPlay, PiP, 200% Boost, Chapters, A-B Loop)

@interface LPChapterTicksView : NSView
@property NSArray<LPChapter *> *chapters;
@property double duration;
@end
@implementation LPChapterTicksView
- (NSView *)hitTest:(NSPoint)point { return nil; }
- (void)drawRect:(NSRect)dirtyRect {
    if (_duration <= 0 || !_chapters.count) return;
    [[NSColor colorWithWhite:1 alpha:0.65] setFill];
    for (LPChapter *c in _chapters) {
        if (c.startSec <= 0.1 || c.startSec >= _duration) continue;
        CGFloat x = floor((c.startSec / _duration) * self.bounds.size.width);
        NSRectFill(NSMakeRect(x, 4, 1.5, self.bounds.size.height - 8));
    }
}
@end

@interface LPVideoHostView () <AVPictureInPictureControllerDelegate>
@end

@implementation LPVideoHostView {
    NSString *_path;
    BOOL _isDemuxed;
    BOOL _audioOnly;
    AVPlayer *_avPlayer;
    AVPlayerLayer *_avLayer;
    LPBoostCtx *_boostCtx;
    id _avEndObs;
    LPMediaEngine *_engine;
    AVPictureInPictureController *_pip;
    NSString *_remuxTempPath;

    NSArray<LPChapter *> *_chapters;
    NSArray<LPSubCue *> *_externalSubs;
    BOOL _externalSubsEnabled;
    double _subDelaySec;
    NSInteger _subSizeIdx; // 0=16pt, 1=20pt, 2=26pt

    BOOL _loop;
    double _abStart, _abEnd; // -1 = unset
    NSInteger _aspectMode;   // 0=Default, 1=Fill, 2=16:9, 3=4:3, 4=2.35:1
    NSInteger _rotQuarter;   // 0..3
    float _speed;
    float _volume;           // 0.0 .. 2.0 (200% boost)
    BOOL _muted;
    BOOL _scrubbing;

    IOPMAssertionID _sleepAssertion;
    BOOL _holdingSleep;

    NSView *_videoSurface;
    NSView *_audioCard;
    NSImageView *_artView;
    NSTextField *_audioTitle, *_audioSub, *_audioMeta;
    NSTextField *_subLabel;
    NSView *_hud;
    NSButton *_playBtn;
    NSSlider *_scrubber;
    LPChapterTicksView *_ticks;
    NSTextField *_timeLabel;
    NSButton *_speedBtn;
    NSButton *_loopBtn;
    NSButton *_tracksBtn;
    NSButton *_pipBtn;
    AVRoutePickerView *_routePicker;
    NSButton *_muteBtn;
    NSSlider *_volSlider;
    NSButton *_frameBtn;
    NSTimer *_uiTimer;
    NSTimer *_hideHudTimer;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        _speed = 1.0f;
        _volume = 1.0f;
        _abStart = -1.0; _abEnd = -1.0;
        _subSizeIdx = [NSUserDefaults.standardUserDefaults integerForKey:@"subtitleSizeIdx"];
        if (_subSizeIdx < 0 || _subSizeIdx > 2) _subSizeIdx = 1;

        _videoSurface = [[NSView alloc] initWithFrame:self.bounds];
        _videoSurface.wantsLayer = YES;
        _videoSurface.layer.backgroundColor = NSColor.blackColor.CGColor;
        [self addSubview:_videoSurface];

        // Audio album-art card (shown when playing audio-only files)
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

        _subLabel = [NSTextField wrappingLabelWithString:@""];
        _subLabel.alignment = NSTextAlignmentCenter;
        _subLabel.textColor = NSColor.whiteColor;
        _subLabel.wantsLayer = YES;
        _subLabel.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.68].CGColor;
        _subLabel.layer.cornerRadius = 8;
        _subLabel.hidden = YES;
        [self applySubtitleFont];
        [self addSubview:_subLabel];

        // Translucent bottom controls pill
        _hud = [NSView new];
        _hud.wantsLayer = YES;
        _hud.layer.backgroundColor = [NSColor colorWithWhite:0.08 alpha:0.88].CGColor;
        _hud.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.16].CGColor;
        _hud.layer.borderWidth = 1;
        _hud.layer.cornerRadius = 16;

        NSButton *(^mkBtn)(NSString *, NSString *, SEL) = ^NSButton *(NSString *sym, NSString *tip, SEL sel) {
            NSButton *b = [NSButton buttonWithImage:LPSymbol(sym) target:self action:sel];
            b.bordered = NO;
            b.contentTintColor = NSColor.whiteColor;
            b.toolTip = tip;
            [_hud addSubview:b];
            return b;
        };
        _playBtn = mkBtn(@"pause.fill", @"Play / Pause (Space / K)", @selector(togglePlay:));
        _scrubber = [NSSlider sliderWithValue:0 minValue:0 maxValue:1 target:self action:@selector(scrubMoved:)];
        _scrubber.continuous = YES;
        [_hud addSubview:_scrubber];
        _ticks = [LPChapterTicksView new];
        [_hud addSubview:_ticks];

        _timeLabel = [NSTextField labelWithString:@"0:00 / 0:00"];
        _timeLabel.font = [NSFont monospacedDigitSystemFontOfSize:11 weight:NSFontWeightMedium];
        _timeLabel.textColor = [NSColor colorWithWhite:1 alpha:0.85];
        _timeLabel.alignment = NSTextAlignmentRight;
        [_hud addSubview:_timeLabel];

        _speedBtn = [NSButton buttonWithTitle:@"1×" target:self action:@selector(cycleSpeed:)];
        _speedBtn.bordered = NO;
        _speedBtn.font = [NSFont monospacedDigitSystemFontOfSize:11.5 weight:NSFontWeightSemibold];
        _speedBtn.contentTintColor = NSColor.whiteColor;
        _speedBtn.toolTip = @"Playback speed ([ / ])";
        [_hud addSubview:_speedBtn];

        _loopBtn = mkBtn(@"repeat", @"Loop playback", @selector(toggleLoop:));
        _loopBtn.contentTintColor = NSColor.secondaryLabelColor;
        _tracksBtn = mkBtn(@"captions.bubble", @"Audio, Subtitles & Chapters", @selector(showTracksMenu:));
        _pipBtn = mkBtn(@"pip.enter", @"Picture in Picture (⌃⌘P)", @selector(hitPiP:));
        _routePicker = [[AVRoutePickerView alloc] initWithFrame:NSMakeRect(0, 0, 24, 24)];
        _routePicker.routePickerButtonBordered = NO;
        [_routePicker setRoutePickerButtonColor:NSColor.whiteColor forState:AVRoutePickerViewButtonStateNormal];
        [_routePicker setRoutePickerButtonColor:NSColor.controlAccentColor forState:AVRoutePickerViewButtonStateActive];
        _routePicker.toolTip = @"AirPlay / Cast";
        [_hud addSubview:_routePicker];

        _muteBtn = mkBtn(@"speaker.wave.2.fill", @"Mute (M)", @selector(toggleMute:));
        _volSlider = [NSSlider sliderWithValue:1.0 minValue:0.0 maxValue:2.0 target:self action:@selector(volumeMoved:)];
        _volSlider.continuous = YES;
        _volSlider.controlSize = NSControlSizeMini;
        _volSlider.toolTip = @"Volume (up to 200% boost, ↑/↓)";
        [_hud addSubview:_volSlider];

        _frameBtn = mkBtn(@"camera.aperture", @"Save current frame", @selector(grabFrame:));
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
    static const CGFloat sizes[3] = {16.0, 20.0, 26.0};
    _subLabel.font = [NSFont systemFontOfSize:sizes[MIN(2, MAX(0, _subSizeIdx))] weight:NSFontWeightSemibold];
}

- (void)applyLayerTransform {
    CALayer *layer = _avLayer ?: _engine.displayLayer;
    if (!layer) return;
    NSRect b = _videoSurface.bounds;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    layer.transform = CATransform3DIdentity;
    layer.frame = b;
    if (_avLayer) _avLayer.videoGravity = (_aspectMode == 1) ? AVLayerVideoGravityResizeAspectFill : AVLayerVideoGravityResizeAspect;
    if (_engine) _engine.displayLayer.videoGravity = (_aspectMode == 1) ? AVLayerVideoGravityResizeAspectFill : AVLayerVideoGravityResizeAspect;

    CATransform3D xf = CATransform3DIdentity;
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
        _audioCard.frame = NSMakeRect(floor(NSMidX(b) - cw / 2), floor(NSMidY(b) - ch / 2 + 24), cw, ch);
        _artView.frame = NSMakeRect(floor((cw - 220) / 2), ch - 224, 220, 220);
        _audioTitle.frame = NSMakeRect(0, 76, cw, 24);
        _audioSub.frame = NSMakeRect(0, 52, cw, 18);
        _audioMeta.frame = NSMakeRect(0, 28, cw, 16);
    }

    CGFloat hw = MIN(780, MAX(440, b.size.width - 36));
    _hud.frame = NSMakeRect(floor(NSMidX(b) - hw / 2), 18, hw, 42);
    _playBtn.frame = NSMakeRect(10, 9, 24, 24);
    CGFloat rx = hw - 10;
    if (!_audioOnly) { rx -= 26; _frameBtn.frame = NSMakeRect(rx, 9, 24, 24); }
    _frameBtn.hidden = _audioOnly;
    rx -= 58; _volSlider.frame = NSMakeRect(rx, 13, 54, 16);
    rx -= 24; _muteBtn.frame = NSMakeRect(rx, 9, 22, 24);
    rx -= 28; _routePicker.frame = NSMakeRect(rx, 9, 24, 24);
    if (!_audioOnly && AVPictureInPictureController.isPictureInPictureSupported) {
        rx -= 26; _pipBtn.frame = NSMakeRect(rx, 9, 24, 24);
        _pipBtn.hidden = NO;
    } else {
        _pipBtn.hidden = YES;
    }
    rx -= 26; _tracksBtn.frame = NSMakeRect(rx, 9, 24, 24);
    rx -= 26; _loopBtn.frame = NSMakeRect(rx, 9, 24, 24);
    rx -= 36; _speedBtn.frame = NSMakeRect(rx, 9, 32, 24);
    rx -= 92; _timeLabel.frame = NSMakeRect(rx, 13, 88, 16);
    CGFloat sx = 38, sw = MAX(60, rx - sx - 6);
    _scrubber.frame = NSMakeRect(sx, 11, sw, 20);
    _ticks.frame = NSMakeRect(sx + 6, 11, MAX(1, sw - 12), 20);
    _ticks.needsDisplay = YES;

    if (!_subLabel.hidden) {
        CGFloat maxW = MIN(b.size.width - 80, 760);
        NSSize sz = [_subLabel sizeThatFits:NSMakeSize(maxW, 200)];
        CGFloat sw2 = MIN(maxW, sz.width + 24), sh2 = sz.height + 10;
        _subLabel.frame = NSMakeRect(floor(NSMidX(b) - sw2 / 2), 74, sw2, sh2);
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
        _boostCtx = ctx; // owned by tap; freed in BoostTapFinalize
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
    _ticks.chapters = chaps;
    _ticks.duration = [self durationSeconds];
    _ticks.needsDisplay = YES;
}

- (void)openStreamURL:(NSURL *)url {
    if (!url) return;
    [self openPath:url.absoluteString];
}

- (void)openPath:(NSString *)path {
    [self stop];
    _path = path;
    _isDemuxed = LPIsDemuxedPath(path);
    _audioOnly = LPIsAudioPath(path);
    _chapters = @[];
    _ticks.chapters = @[];
    _externalSubs = nil;
    _externalSubsEnabled = NO;
    _subDelaySec = 0.0;
    _abStart = -1.0; _abEnd = -1.0;
    _aspectMode = 0; _rotQuarter = 0;
    _speed = 1.0f;
    _speedBtn.title = @"1×";
    _subLabel.hidden = YES;
    _audioCard.hidden = YES;

    if (!LPIsPhotoURI(path) && !LPIsStreamURL(path) && !_audioOnly) {
        NSString *stem = path.stringByDeletingPathExtension;
        for (NSString *ext in @[@"srt", @"vtt"]) {
            NSString *cand = [stem stringByAppendingPathExtension:ext];
            if ([NSFileManager.defaultManager fileExistsAtPath:cand]) {
                [self loadSubtitleURL:[NSURL fileURLWithPath:cand]];
                break;
            }
        }
    }

    double resumeSec = LoadResumePosition(path);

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
            _ticks.chapters = _chapters;
            _ticks.duration = _engine.duration;
            if (_audioOnly) {
                [self setupAudioCardForPath:path asset:nil];
            } else {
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
            LPToast(@"Unsupported container or codec");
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
            if (s->_audioOnly) [s setupAudioCardForPath:path asset:item.asset];
            else [s loadAVChaptersFromAsset:item.asset];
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
        };
        if (LPIsStreamURL(path)) attachItem([AVPlayerItem playerItemWithURL:[NSURL URLWithString:path]]);
        else if (LPIsPhotoURI(path)) LPPhotoRequestPlayerItem(path, attachItem);
        else attachItem([AVPlayerItem playerItemWithURL:[NSURL fileURLWithPath:path]]);
    }

    [self showHudTemporarily];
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
    if (_path.length) SaveResumePosition(_path, 0, [self durationSeconds]);
    [self setSleepPrevented:NO];
    if ([NSUserDefaults.standardUserDefaults boolForKey:@"autoPlayNext"]) {
        LPEvent(@"next", @"", 0);
    }
}

- (void)stop {
    if (_path.length) SaveResumePosition(_path, [self currentSeconds], [self durationSeconds]);
    [self setSleepPrevented:NO];
    [_uiTimer invalidate]; _uiTimer = nil;
    [_hideHudTimer invalidate]; _hideHudTimer = nil;
    if (_pip.isPictureInPictureActive) [_pip stopPictureInPicture];
    _pip = nil;
    _routePicker.player = nil;
    if (_avEndObs) { [NSNotificationCenter.defaultCenter removeObserver:_avEndObs]; _avEndObs = nil; }
    _boostCtx = NULL;
    [_avPlayer pause];
    [_avPlayer replaceCurrentItemWithPlayerItem:nil];
    _avPlayer = nil;
    [_avLayer removeFromSuperlayer];
    _avLayer = nil;
    if (_engine) { [_engine close]; [_engine.displayLayer removeFromSuperlayer]; _engine = nil; }
    if (_remuxTempPath) { [NSFileManager.defaultManager removeItemAtPath:_remuxTempPath error:nil]; _remuxTempPath = nil; }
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
    // Enforce A-B loop when both markers are set
    if (_abStart >= 0 && _abEnd > _abStart && cur >= _abEnd && [self isCurrentlyPlaying]) {
        [self seekTo:_abStart];
        cur = _abStart;
    }
    if (!_scrubbing && dur > 0) {
        _scrubber.maxValue = dur;
        _scrubber.doubleValue = MIN(dur, cur);
        if (_ticks.duration != dur) { _ticks.duration = dur; _ticks.needsDisplay = YES; }
    }
    _timeLabel.stringValue = [NSString stringWithFormat:@"%@ / %@", LPFormatDuration(cur), LPFormatDuration(dur)];
    BOOL playing = [self isCurrentlyPlaying];
    _playBtn.image = LPSymbol(playing ? @"pause.fill" : @"play.fill");
    [self setSleepPrevented:playing];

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

- (void)togglePlay:(id)sender {
    if ([self isCurrentlyPlaying]) {
        if (_engine) [_engine pause]; else [_avPlayer pause];
        if (_path.length) SaveResumePosition(_path, [self currentSeconds], [self durationSeconds]);
    } else {
        double cur = [self currentSeconds], dur = [self durationSeconds];
        if (dur > 0 && cur >= dur - 0.15) [self seekTo:0];
        if (_engine) [_engine play]; else _avPlayer.rate = _speed;
    }
    [self updateUI];
    [self showHudTemporarily];
}

- (void)seekTo:(double)seconds {
    double dur = [self durationSeconds];
    double target = dur > 0 ? MAX(0, MIN(dur, seconds)) : MAX(0, seconds);
    if (_engine) [_engine seekToSeconds:target];
    else [_avPlayer seekToTime:CMTimeMakeWithSeconds(target, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    [self updateUI];
}

- (void)scrubMoved:(NSSlider *)slider {
    NSEvent *ev = NSApp.currentEvent;
    _scrubbing = (ev.type == NSEventTypeLeftMouseDragged || ev.type == NSEventTypeLeftMouseDown);
    [self seekTo:slider.doubleValue];
    [self showHudTemporarily];
}

- (void)applyVolume:(float)vol announce:(BOOL)announce {
    _volume = MAX(0.0f, MIN(2.0f, vol));
    _volSlider.doubleValue = _volume;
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
    _muteBtn.contentTintColor = (_volume > 1.05f) ? NSColor.controlAccentColor : NSColor.whiteColor;
    if (announce) LPToast([NSString stringWithFormat:@"Volume · %ld%%%@", (long)llround(_volume * 100), _volume > 1.05f ? @" (Boost)" : @""]);
}

- (void)volumeMoved:(NSSlider *)slider { [self applyVolume:(float)slider.doubleValue announce:NO]; }

- (void)applySpeed:(float)next {
    _speed = MAX(0.25f, MIN(4.0f, next));
    _speedBtn.title = (fabsf(_speed - roundf(_speed)) < 0.01f)
        ? [NSString stringWithFormat:@"%.0f×", _speed]
        : [NSString stringWithFormat:@"%.2g×", _speed];
    if (_engine) _engine.rate = _speed;
    else if (_avPlayer.rate > 0) _avPlayer.rate = _speed;
    LPToast([@"Speed · " stringByAppendingString:_speedBtn.title]);
    [self showHudTemporarily];
}

- (void)cycleSpeed:(id)sender {
    static const float steps[] = {0.25f, 0.5f, 0.75f, 1.0f, 1.25f, 1.5f, 2.0f, 3.0f, 4.0f};
    for (int i = 0; i < 9; i++) {
        if (_speed < steps[i] - 0.01f) { [self applySpeed:steps[i]]; return; }
    }
    [self applySpeed:1.0f];
}

- (void)toggleLoop:(id)sender {
    _loop = !_loop;
    if (_engine) _engine.loop = _loop;
    _loopBtn.contentTintColor = _loop ? NSColor.controlAccentColor : NSColor.secondaryLabelColor;
    LPToast(_loop ? @"Loop on" : @"Loop off");
}

- (void)toggleMute:(id)sender {
    _muted = !_muted;
    if (_engine) _engine.muted = _muted;
    else _avPlayer.muted = _muted;
    _muteBtn.image = LPSymbol(_muted ? @"speaker.slash.fill" : @"speaker.wave.2.fill");
    LPToast(_muted ? @"Muted" : @"Unmuted");
}

- (void)hitPiP:(id)sender { [self togglePictureInPicture]; }

- (void)togglePictureInPicture {
    if (!_pip) { LPToast(@"Picture in Picture unavailable"); return; }
    if (_pip.isPictureInPictureActive) [_pip stopPictureInPicture];
    else [_pip startPictureInPicture];
}

- (void)triggerAirPlayOrRemux {
    if (!self.playingVideo) return;
    if (_avPlayer) {
        // Click the native AVRoutePickerView button inside the HUD to pop the AirPlay picker.
        [self showHudTemporarily];
        for (NSView *sub in _routePicker.subviews) {
            if ([sub isKindOfClass:NSButton.class]) { [(NSButton *)sub performClick:nil]; return; }
        }
        LPToast(@"Click the AirPlay icon in the player bar to cast");
        return;
    }
    if (_engine && !_audioOnly && _path.length) {
        // Instant lossless MP4 remux -> hand off at current timestamp to AVPlayer for AirPlay!
        NSString *srcPath = _path;
        double cur = [self currentSeconds];
        NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                             [NSString stringWithFormat:@"redroom-airplay-%@.mp4", NSUUID.UUID.UUIDString]];
        NSURL *dstURL = [NSURL fileURLWithPath:tmpPath];
        LPToast(@"Preparing AirPlay stream (lossless remux)…");
        __weak LPVideoHostView *weakSelf = self;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            BOOL ok = LPRemuxFileToMP4Sync(srcPath, dstURL);
            dispatch_async(dispatch_get_main_queue(), ^{
                LPVideoHostView *s = weakSelf;
                if (!s || ![s->_path isEqual:srcPath]) {
                    [NSFileManager.defaultManager removeItemAtURL:dstURL error:nil];
                    return;
                }
                if (!ok) { LPToast(@"Use Screen Mirroring for this codec"); return; }
                // Swap playback seamlessly to AVPlayer backed by the remuxed MP4 at current time.
                [s->_engine close];
                [s->_engine.displayLayer removeFromSuperlayer];
                s->_engine = nil;
                s->_isDemuxed = NO;
                s->_remuxTempPath = tmpPath;
                s->_avPlayer = [AVPlayer playerWithURL:dstURL];
                s->_avPlayer.allowsExternalPlayback = YES;
                s->_avPlayer.muted = s->_muted;
                s->_avPlayer.volume = MIN(1.0f, s->_volume);
                s->_routePicker.player = s->_avPlayer;
                s->_avLayer = [AVPlayerLayer playerLayerWithPlayer:s->_avPlayer];
                s->_avLayer.frame = s->_videoSurface.bounds;
                s->_avLayer.videoGravity = AVLayerVideoGravityResizeAspect;
                [s->_videoSurface.layer addSublayer:s->_avLayer];
                [s->_avPlayer seekToTime:CMTimeMakeWithSeconds(cur, 600)];
                s->_avPlayer.rate = s->_speed;
                LPToast(@"Ready for AirPlay");
                [s triggerAirPlayOrRemux];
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
        LPToast(@"A–B Loop cleared");
    }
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
    if (!_chapters.count) { LPToast(@"No chapters"); return; }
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
    NSMenuItem *load = [[NSMenuItem alloc] initWithTitle:@"Load Subtitle File (.srt / .vtt)…" action:@selector(openSubtitlePanel:) keyEquivalent:@""];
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
            else LPToast(@"Couldn’t parse subtitle file");
        }
    }];
}

- (void)showHudTemporarily {
    _hud.animator.alphaValue = 1.0;
    [_hideHudTimer invalidate];
    if (_audioOnly) return; // keep HUD visible for audio-only player
    __weak LPVideoHostView *weakSelf = self;
    _hideHudTimer = [NSTimer scheduledTimerWithTimeInterval:2.6 repeats:NO block:^(NSTimer *t) {
        LPVideoHostView *s = weakSelf;
        if (s && [s isCurrentlyPlaying] && !s->_audioOnly) s->_hud.animator.alphaValue = 0.0;
    }];
}

- (void)mouseEntered:(NSEvent *)event { [self showHudTemporarily]; }
- (void)mouseMoved:(NSEvent *)event { [self showHudTemporarily]; }
- (void)mouseDown:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    if (!NSPointInRect(pt, _hud.frame)) [self togglePlay:nil];
}
- (NSMenu *)menuForEvent:(NSEvent *)event { return LPContextMenu(_path); }

- (BOOL)handleKeyEvent:(NSEvent *)event {
    if (!self.playingVideo) return NO;
    NSEventModifierFlags flags = event.modifierFlags & (NSEventModifierFlagShift |
        NSEventModifierFlagCommand | NSEventModifierFlagControl | NSEventModifierFlagOption);
    unsigned short kc = event.keyCode;
    // Space (49) or K (40): play/pause
    if (!flags && (kc == 49 || kc == 40)) { [self togglePlay:nil]; return YES; }
    // J (38) / L (37): seek -10s / +10s
    if (!flags && kc == 38) { [self seekTo:[self currentSeconds] - 10.0]; LPToast(@"−10s"); return YES; }
    if (!flags && kc == 37) { [self seekTo:[self currentSeconds] + 10.0]; LPToast(@"+10s"); return YES; }
    // Option+Left (123) / Option+Right (124): seek -5s / +5s
    if (flags == NSEventModifierFlagOption && kc == 123) { [self seekTo:[self currentSeconds] - 5.0]; LPToast(@"−5s"); return YES; }
    if (flags == NSEventModifierFlagOption && kc == 124) { [self seekTo:[self currentSeconds] + 5.0]; LPToast(@"+5s"); return YES; }
    // Up (126) / Down (125): volume +/-10% (up to 200% boost)
    if (!flags && kc == 126) { [self applyVolume:_volume + 0.10f announce:YES]; return YES; }
    if (!flags && kc == 125) { [self applyVolume:_volume - 0.10f announce:YES]; return YES; }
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
    if (!flags && kc == 33) { [self applySpeed:_speed <= 0.5f ? 0.25f : _speed - 0.25f]; return YES; }
    if (!flags && kc == 30) { [self applySpeed:_speed + 0.25f]; return YES; }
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
            LPRunOnHost(target, ^BOOL { LPToast(@"Enter a valid http:// or https:// URL"); return YES; });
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
        LPRunOnHost(target, ^BOOL { LPToast(@"Couldn’t capture video frame"); return YES; });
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
            LPRunOnHost(target, ^BOOL {
                LPToast(ok ? [@"Saved " stringByAppendingString:panel.URL.lastPathComponent] : @"Couldn’t save frame");
                if (ok) [target dispatch:@"changed" value:@"" number:0];
                return YES;
            });
        }
        CGImageRelease(cg);
    }];
}

@interface LPTrimController : NSObject
@property (weak) LPHost *host;
@property NSString *path;
@property double duration;
@property NSWindow *sheet;
@property NSSlider *startSlider, *endSlider;
@property NSTextField *startLbl, *endLbl, *durLbl;
@end

@implementation LPTrimController
- (void)slidersChanged:(id)sender {
    double s = _startSlider.doubleValue, e = _endSlider.doubleValue;
    if (sender == _startSlider && s >= e - 0.2) { e = MIN(_duration, s + 0.2); _endSlider.doubleValue = e; }
    if (sender == _endSlider && e <= s + 0.2) { s = MAX(0, e - 0.2); _startSlider.doubleValue = s; }
    _startLbl.stringValue = LPFormatDuration(s);
    _endLbl.stringValue = LPFormatDuration(e);
    _durLbl.stringValue = [NSString stringWithFormat:@"Clip length: %@", LPFormatDuration(MAX(0, e - s))];
}
- (void)cancel:(id)s { [_host.window endSheet:_sheet returnCode:NSModalResponseCancel]; }
- (void)apply:(id)s {
    double start = _startSlider.doubleValue, end = _endSlider.doubleValue;
    NSString *path = _path;
    LPHost *target = _host;
    [_host.window endSheet:_sheet returnCode:NSModalResponseOK];

    NSURL *src = [NSURL fileURLWithPath:path];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:src options:nil];
    AVAssetExportSession *exp = [AVAssetExportSession exportSessionWithAsset:asset presetName:AVAssetExportPresetPassthrough];
    if (!exp) { LPRunOnHost(target, ^BOOL { LPToast(@"Couldn’t trim video"); return YES; }); return; }
    NSString *ext = path.pathExtension.lowercaseString;
    AVFileType ft = [ext isEqualToString:@"mov"] ? AVFileTypeQuickTimeMovie : AVFileTypeMPEG4;
    NSString *outExt = [ext isEqualToString:@"mov"] ? @"mov" : @"mp4";
    NSURL *dir = src.URLByDeletingLastPathComponent;
    NSString *base = [path.lastPathComponent.stringByDeletingPathExtension stringByAppendingString:@"-trimmed"];
    NSURL *dst = [dir URLByAppendingPathComponent:[NSString stringWithFormat:@"%@.%@", base, outExt]];
    for (int n = 2; n < 1000 && [NSFileManager.defaultManager fileExistsAtPath:dst.path]; n++)
        dst = [dir URLByAppendingPathComponent:[NSString stringWithFormat:@"%@ %d.%@", base, n, outExt]];
    exp.outputURL = dst;
    exp.outputFileType = ft;
    exp.timeRange = CMTimeRangeFromTimeToTime(CMTimeMakeWithSeconds(start, 600), CMTimeMakeWithSeconds(end, 600));
    LPRunOnHost(target, ^BOOL { LPToast(@"Trimming video losslessly…"); return YES; });
    [exp exportAsynchronouslyWithCompletionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            BOOL ok = (exp.status == AVAssetExportSessionStatusCompleted);
            LPRunOnHost(target, ^BOOL {
                LPToast(ok ? [@"Saved " stringByAppendingString:dst.lastPathComponent] : @"Couldn’t trim video");
                if (ok) [target dispatch:@"changed" value:@"" number:0];
                return YES;
            });
        });
    }];
}
@end

static LPTrimController *activeTrimCtrl;

void LPPresentTrimVideoSheet(LPHost *target, NSString *path) {
    if (!LPCanReadDiskFile(path) || !LPIsVideoPath(path) || LPIsDemuxedPath(path)) return;
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path] options:nil];
    double dur = CMTimeGetSeconds(asset.duration);
    if (!isfinite(dur) || dur <= 0.4) {
        LPRunOnHost(target, ^BOOL { LPToast(@"Video is too short to trim"); return YES; });
        return;
    }
    LPTrimController *ctrl = [LPTrimController new];
    ctrl.host = target; ctrl.path = path; ctrl.duration = dur;
    activeTrimCtrl = ctrl;

    NSWindow *sheet = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 420, 196)
                                                  styleMask:NSWindowStyleMaskTitled
                                                    backing:NSBackingStoreBuffered defer:NO];
    ctrl.sheet = sheet;
    NSView *cv = sheet.contentView;

    NSTextField *hdr = [NSTextField labelWithString:@"Lossless Trim Video"];
    hdr.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    hdr.frame = NSMakeRect(20, 158, 380, 22);
    [cv addSubview:hdr];

    NSTextField *ls = [NSTextField labelWithString:@"Start:"];
    ls.frame = NSMakeRect(20, 122, 44, 18); [cv addSubview:ls];
    NSSlider *ss = [NSSlider sliderWithValue:0 minValue:0 maxValue:dur target:ctrl action:@selector(slidersChanged:)];
    ss.frame = NSMakeRect(68, 120, 272, 22); ctrl.startSlider = ss; [cv addSubview:ss];
    NSTextField *sl = [NSTextField labelWithString:@"0:00"];
    sl.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
    sl.alignment = NSTextAlignmentRight; sl.frame = NSMakeRect(346, 122, 54, 18);
    ctrl.startLbl = sl; [cv addSubview:sl];

    NSTextField *le = [NSTextField labelWithString:@"End:"];
    le.frame = NSMakeRect(20, 88, 44, 18); [cv addSubview:le];
    NSSlider *es = [NSSlider sliderWithValue:dur minValue:0 maxValue:dur target:ctrl action:@selector(slidersChanged:)];
    es.frame = NSMakeRect(68, 86, 272, 22); ctrl.endSlider = es; [cv addSubview:es];
    NSTextField *el = [NSTextField labelWithString:LPFormatDuration(dur)];
    el.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightMedium];
    el.alignment = NSTextAlignmentRight; el.frame = NSMakeRect(346, 88, 54, 18);
    ctrl.endLbl = el; [cv addSubview:el];

    NSTextField *dl = [NSTextField labelWithString:@""];
    dl.font = [NSFont monospacedDigitSystemFontOfSize:12 weight:NSFontWeightRegular];
    dl.textColor = NSColor.secondaryLabelColor;
    dl.frame = NSMakeRect(20, 56, 380, 18); ctrl.durLbl = dl; [cv addSubview:dl];

    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:ctrl action:@selector(cancel:)];
    cancel.frame = NSMakeRect(228, 14, 80, 28); cancel.keyEquivalent = @"\033"; [cv addSubview:cancel];
    NSButton *go = [NSButton buttonWithTitle:@"Trim" target:ctrl action:@selector(apply:)];
    go.frame = NSMakeRect(316, 14, 84, 28); go.keyEquivalent = @"\r";
    go.bezelColor = NSColor.controlAccentColor; [cv addSubview:go];

    [ctrl slidersChanged:nil];
    [target.window beginSheet:sheet completionHandler:^(NSModalResponse resp) { activeTrimCtrl = nil; }];
}
