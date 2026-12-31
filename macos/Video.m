#import "Window.h"
#import <VideoToolbox/VideoToolbox.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <sys/mman.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>

#pragma mark - Blood MKV Track / Cue Decoders

@interface LPMkvTrackInfo : NSObject
@property uint64_t number;
@property uint8_t kind; // 1=video, 2=audio, 17=subtitle
@property BOOL isDefault;
@property uint32_t width, height, displayWidth, displayHeight;
@property uint32_t channels, bitDepth;
@property double sampleRate;
@property uint64_t codecDelayNs, defaultDurationNs;
@property uint64_t codecPrivateOff, codecPrivateLen;
@property uint32_t colorPrimaries, colorTransfer, colorMatrix, colorRange;
@property NSString *codecID, *language, *name;
- (NSString *)displayLabel;
@end

@implementation LPMkvTrackInfo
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

static NSArray<LPMkvTrackInfo *> *ReadMkvInfo(uint64_t handle, int64_t *outDurNs) {
    size_t cap = 4096;
    uint8_t *buf = malloc(cap);
    uint64_t need = redroom_mkv_info(handle, buf, cap);
    if (need > cap) {
        buf = realloc(buf, (size_t)need);
        need = redroom_mkv_info(handle, buf, (size_t)need);
    }
    NSMutableArray<LPMkvTrackInfo *> *tracks = [NSMutableArray array];
    if (need < 24) { free(buf); return tracks; }
    int64_t durNs = 0;
    uint32_t trackCount = 0;
    memcpy(&durNs, buf, 8);
    memcpy(&trackCount, buf + 16, 4);
    if (outDurNs) *outDurNs = durNs;
    size_t pos = 24;
    for (uint32_t i = 0; i < trackCount && pos + 88 <= need; i++) {
        LPMkvTrackInfo *t = [LPMkvTrackInfo new];
        uint64_t num, srBits, cdelay, ddur, cpoff, cplen;
        uint32_t w, h, dw, dh, ch, bd, cp, ct, cm, cr;
        memcpy(&num, buf + pos, 8); pos += 8;
        t.number = num;
        t.kind = buf[pos++];
        t.isDefault = buf[pos++] != 0;
        pos += 2; // padding
        memcpy(&w, buf + pos, 4); pos += 4;
        memcpy(&h, buf + pos, 4); pos += 4;
        memcpy(&dw, buf + pos, 4); pos += 4;
        memcpy(&dh, buf + pos, 4); pos += 4;
        memcpy(&ch, buf + pos, 4); pos += 4;
        memcpy(&bd, buf + pos, 4); pos += 4;
        memcpy(&srBits, buf + pos, 8); pos += 8;
        memcpy(&cdelay, buf + pos, 8); pos += 8;
        memcpy(&ddur, buf + pos, 8); pos += 8;
        memcpy(&cpoff, buf + pos, 8); pos += 8;
        memcpy(&cplen, buf + pos, 8); pos += 8;
        memcpy(&cp, buf + pos, 4); pos += 4;
        memcpy(&ct, buf + pos, 4); pos += 4;
        memcpy(&cm, buf + pos, 4); pos += 4;
        memcpy(&cr, buf + pos, 4); pos += 4;
        double sr = 0;
        memcpy(&sr, &srBits, 8);
        t.width = w; t.height = h; t.displayWidth = dw; t.displayHeight = dh;
        t.channels = ch; t.bitDepth = bd; t.sampleRate = sr;
        t.codecDelayNs = cdelay; t.defaultDurationNs = ddur;
        t.codecPrivateOff = cpoff; t.codecPrivateLen = cplen;
        t.colorPrimaries = cp; t.colorTransfer = ct; t.colorMatrix = cm; t.colorRange = cr;
        t.codecID = ReadLPStr(buf, (size_t)need, &pos);
        t.language = ReadLPStr(buf, (size_t)need, &pos);
        t.name = ReadLPStr(buf, (size_t)need, &pos);
        [tracks addObject:t];
    }
    free(buf);
    return tracks;
}

static NSData *BuildVPCCAtom(LPMkvTrackInfo *t, const uint8_t *priv, size_t privLen, const uint8_t *firstFrame, size_t firstLen) {
    uint8_t profile = 0, level = 10, bitDepth = 8, chroma = 1;
    // Parse Matroska VP9 CodecPrivate feature TLV if present (id 1=profile, 2=level, 3=bitDepth, 4=chroma)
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
    // If CodecPrivate is absent (common in WebM), sniff VP9 uncompressed header profile/bitDepth.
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
        1, 0, 0, 0, // version=1, flags=0
        profile, level,
        (uint8_t)(((bitDepth & 0xF) << 4) | ((chroma & 0x7) << 1) | fullRange),
        primaries, transfer, matrix,
        0, 0 // codecInitializationDataSize = 0
    };
    return [NSData dataWithBytes:vpcc length:sizeof(vpcc)];
}

static CMVideoFormatDescriptionRef CreateVideoFormat(LPMkvTrackInfo *t, const uint8_t *fileBytes, size_t fileLen,
                                                     const uint8_t *firstFrame, size_t firstLen) {
    RegisterSupplementalDecoders();
    CMVideoCodecType ctype = 0;
    NSString *atomKey = nil;
    NSData *atomData = nil;
    const uint8_t *priv = (t.codecPrivateLen && t.codecPrivateOff + t.codecPrivateLen <= fileLen)
        ? (fileBytes + t.codecPrivateOff) : NULL;
    size_t privLen = priv ? (size_t)t.codecPrivateLen : 0;

    if ([t.codecID isEqualToString:@"V_MPEG4/ISO/AVC"]) {
        ctype = kCMVideoCodecType_H264;
        atomKey = @"avcC";
        if (privLen) atomData = [NSData dataWithBytes:priv length:privLen];
    } else if ([t.codecID isEqualToString:@"V_MPEGH/ISO/HEVC"]) {
        ctype = kCMVideoCodecType_HEVC;
        atomKey = @"hvcC";
        if (privLen) atomData = [NSData dataWithBytes:priv length:privLen];
    } else if ([t.codecID isEqualToString:@"V_VP9"]) {
        ctype = kCMVideoCodecType_VP9;
        atomKey = @"vpcC";
        atomData = BuildVPCCAtom(t, priv, privLen, firstFrame, firstLen);
    } else if ([t.codecID isEqualToString:@"V_AV1"]) {
        ctype = kCMVideoCodecType_AV1;
        atomKey = @"av1C";
        if (privLen) atomData = [NSData dataWithBytes:priv length:privLen];
    } else if ([t.codecID isEqualToString:@"V_MPEG2"]) {
        ctype = kCMVideoCodecType_MPEG2Video;
    } else if ([t.codecID isEqualToString:@"V_PRORES"]) {
        ctype = (privLen >= 4) ? ((CMVideoCodecType)priv[0] << 24 | (CMVideoCodecType)priv[1] << 16 |
                                  (CMVideoCodecType)priv[2] << 8 | (CMVideoCodecType)priv[3])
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
    // Standard ES_Descriptor (tag 3) -> DecoderConfigDescriptor (tag 4) -> DecoderSpecificInfo (tag 5) -> SLConfig (tag 6)
    NSMutableData *d = [NSMutableData dataWithCapacity:ascLen + 32];
    uint8_t dsiLen = (uint8_t)ascLen;
    uint8_t dcLen = (uint8_t)(13 + 2 + dsiLen);
    uint8_t esLen = (uint8_t)(3 + 2 + dcLen + 3);
    uint8_t head[] = {
        0x03, esLen, 0x00, 0x01, 0x00, // ES_DescrTag, ES_ID=1, flags=0
        0x04, dcLen, 0x40, 0x15, 0x00, 0x00, 0x00, // objectType=0x40 (MPEG-4 Audio), streamType=Audio
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, // maxBitrate, avgBitrate
        0x05, dsiLen
    };
    [d appendBytes:head length:sizeof(head)];
    [d appendBytes:asc length:ascLen];
    uint8_t tail[] = { 0x06, 0x01, 0x02 }; // SLConfigDescriptor
    [d appendBytes:tail length:sizeof(tail)];
    return d;
}

static CMAudioFormatDescriptionRef CreateAudioFormat(LPMkvTrackInfo *t, const uint8_t *fileBytes, size_t fileLen) {
    AudioStreamBasicDescription asbd;
    memset(&asbd, 0, sizeof(asbd));
    asbd.mSampleRate = t.sampleRate > 0 ? t.sampleRate : 48000.0;
    asbd.mChannelsPerFrame = t.channels ? t.channels : 2;
    const uint8_t *priv = (t.codecPrivateLen && t.codecPrivateOff + t.codecPrivateLen <= fileLen)
        ? (fileBytes + t.codecPrivateOff) : NULL;
    size_t privLen = priv ? (size_t)t.codecPrivateLen : 0;
    NSData *cookie = nil;

    if ([t.codecID isEqualToString:@"A_OPUS"]) {
        asbd.mFormatID = kAudioFormatOpus;
        asbd.mSampleRate = 48000.0;
        asbd.mFramesPerPacket = 960;
    } else if ([t.codecID isEqualToString:@"A_AAC"] || [t.codecID hasPrefix:@"A_AAC/"]) {
        asbd.mFormatID = kAudioFormatMPEG4AAC;
        asbd.mFramesPerPacket = 1024;
        if (privLen) cookie = BuildESDSFromASC(priv, privLen);
    } else if ([t.codecID isEqualToString:@"A_FLAC"]) {
        asbd.mFormatID = kAudioFormatFLAC;
        if (privLen > 4 && memcmp(priv, "fLaC", 4) == 0)
            cookie = [NSData dataWithBytes:priv + 4 length:privLen - 4];
        else if (privLen)
            cookie = [NSData dataWithBytes:priv length:privLen];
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
        if (privLen) cookie = [NSData dataWithBytes:priv length:privLen];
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

#pragma mark - Hardware MKV/WebM Thumbnail & Metadata Probes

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

BOOL LPMKVProbeDimensions(NSString *path, NSUInteger *outW, NSUInteger *outH, double *outDuration, NSString **outCodec) {
    int fd = -1; const uint8_t *bytes = NULL; size_t len = 0;
    if (!MMapFile(path, &fd, &bytes, &len)) return NO;
    uint64_t h = redroom_mkv_open(bytes, len);
    BOOL ok = NO;
    if (h) {
        int64_t durNs = 0;
        NSArray<LPMkvTrackInfo *> *tracks = ReadMkvInfo(h, &durNs);
        for (LPMkvTrackInfo *t in tracks) {
            if (t.kind == 1) {
                if (outW) *outW = t.displayWidth ?: t.width;
                if (outH) *outH = t.displayHeight ?: t.height;
                if (outCodec) *outCodec = t.codecID;
                ok = YES;
                break;
            }
        }
        if (outDuration) *outDuration = durNs > 0 ? (double)durNs / 1e9 : 0.0;
        redroom_mkv_drop(h);
    }
    munmap((void *)bytes, len);
    close(fd);
    return ok;
}

typedef struct {
    CGImageRef image;
} LPThumbCtx;

static void ThumbDecodeCallback(void *refCon, void *frameRefCon, OSStatus status,
                                VTDecodeInfoFlags flags, CVImageBufferRef imageBuffer,
                                CMTime pts, CMTime dur) {
    LPThumbCtx *ctx = (LPThumbCtx *)refCon;
    if (status == noErr && imageBuffer && !ctx->image) {
        VTCreateCGImageFromCVPixelBuffer(imageBuffer, NULL, &ctx->image);
    }
}

LPImage *LPDecodeMKVThumb(NSString *path) {
    int fd = -1; const uint8_t *bytes = NULL; size_t len = 0;
    if (!MMapFile(path, &fd, &bytes, &len)) return nil;
    uint64_t handle = redroom_mkv_open(bytes, len);
    LPImage *res = nil;
    if (handle) {
        int64_t durNs = 0;
        NSArray<LPMkvTrackInfo *> *tracks = ReadMkvInfo(handle, &durNs);
        LPMkvTrackInfo *vTrack = nil;
        for (LPMkvTrackInfo *t in tracks) if (t.kind == 1) { vTrack = t; break; }
        if (vTrack) {
            const uint8_t *firstFrame = NULL;
            size_t firstLen = 0;
            if ([vTrack.codecID isEqualToString:@"V_VP9"] && !vTrack.codecPrivateLen) {
                LPMkvPacket peek;
                while (redroom_mkv_next(handle, bytes, len, &peek)) {
                    if (peek.track_num == vTrack.number && peek.length && peek.offset + peek.length <= len) {
                        firstFrame = bytes + peek.offset;
                        firstLen = (size_t)peek.length;
                        break;
                    }
                }
                redroom_mkv_seek(handle, bytes, len, 0);
            }
            CMVideoFormatDescriptionRef fmt = CreateVideoFormat(vTrack, bytes, len, firstFrame, firstLen);
            if (fmt) {
                LPThumbCtx ctx = { NULL };
                VTDecompressionOutputCallbackRecord cb = { ThumbDecodeCallback, &ctx };
                VTDecompressionSessionRef sess = NULL;
                if (VTDecompressionSessionCreate(kCFAllocatorDefault, fmt, NULL, NULL, &cb, &sess) == noErr && sess) {
                    LPMkvPacket pkt;
                    int tries = 0;
                    while (tries < 60 && !ctx.image && redroom_mkv_next(handle, bytes, len, &pkt)) {
                        if (pkt.track_num != vTrack.number || !pkt.length || pkt.offset + pkt.length > len) continue;
                        if (tries == 0 && !(pkt.flags & 1)) continue;
                        tries++;
                        CMBlockBufferRef bb = NULL;
                        if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, (size_t)pkt.length,
                                kCFAllocatorDefault, NULL, 0, (size_t)pkt.length, 0, &bb) == noErr && bb) {
                            CMBlockBufferReplaceDataBytes(bytes + pkt.offset, bb, 0, (size_t)pkt.length);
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
        }
        redroom_mkv_drop(handle);
    }
    munmap((void *)bytes, len);
    close(fd);
    return res;
}

#pragma mark - Blood-Demuxed Hardware MKV/WebM Player Engine

@interface LPMKVEngine : NSObject
@property (readonly) AVSampleBufferDisplayLayer *displayLayer;
@property (readonly) double duration;
@property (readonly) NSArray<LPMkvTrackInfo *> *audioTracks;
@property (readonly) NSArray<LPMkvTrackInfo *> *subtitleTracks;
@property uint64_t activeAudioTrack;
@property uint64_t activeSubtitleTrack; // 0 = off
@property BOOL loop;
@property float rate;
@property BOOL muted;
@property (copy) void (^onSubtitle)(NSString *text);
- (BOOL)openPath:(NSString *)path;
- (void)play;
- (void)pause;
- (BOOL)isPlaying;
- (double)currentTime;
- (void)seekToSeconds:(double)seconds;
- (void)stepFrameForward;
- (void)selectAudioTrack:(uint64_t)trackNum;
- (void)selectSubtitleTrack:(uint64_t)trackNum;
- (CGImageRef)copyFrameAtCurrentTime CF_RETURNS_RETAINED;
- (void)close;
@end

@implementation LPMKVEngine {
    NSString *_path;
    int _fd;
    const uint8_t *_bytes;
    size_t _fileLen;
    uint64_t _demux;
    NSArray<LPMkvTrackInfo *> *_allTracks;
    LPMkvTrackInfo *_videoTrack;
    CMVideoFormatDescriptionRef _videoFmt;
    CMAudioFormatDescriptionRef _audioFmt;
    AVSampleBufferRenderSynchronizer *_sync;
    AVSampleBufferAudioRenderer *_audio;
    dispatch_queue_t _demuxQueue;
    BOOL _eof;
    BOOL _playing;
    BOOL _closed;
    int64_t _lastVideoPtsNs;
    NSMutableArray<LPSubCue *> *_embeddedSubs;
    dispatch_source_t _pumpTimer;
    uint64_t _generation;
}

- (instancetype)init {
    if ((self = [super init])) {
        _fd = -1;
        _rate = 1.0f;
        _displayLayer = [AVSampleBufferDisplayLayer layer];
        _displayLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        _demuxQueue = dispatch_queue_create("app.redroom.mkv.demux", DISPATCH_QUEUE_SERIAL);
        _embeddedSubs = [NSMutableArray array];
    }
    return self;
}

- (void)dealloc { [self close]; }

- (BOOL)openPath:(NSString *)path {
    [self close];
    _path = path;
    _closed = NO;
    if (!MMapFile(path, &_fd, &_bytes, &_fileLen)) return NO;
    _demux = redroom_mkv_open(_bytes, _fileLen);
    if (!_demux) { [self close]; return NO; }

    int64_t durNs = 0;
    _allTracks = ReadMkvInfo(_demux, &durNs);
    _duration = durNs > 0 ? (double)durNs / 1e9 : 0.0;

    NSMutableArray<LPMkvTrackInfo *> *auds = [NSMutableArray array];
    NSMutableArray<LPMkvTrackInfo *> *subs = [NSMutableArray array];
    for (LPMkvTrackInfo *t in _allTracks) {
        if (t.kind == 1 && (!_videoTrack || t.isDefault)) _videoTrack = t;
        else if (t.kind == 2) [auds addObject:t];
        else if (t.kind == 17) [subs addObject:t];
    }
    _audioTracks = auds;
    _subtitleTracks = subs;

    if (!_videoTrack) { [self close]; return NO; }
    const uint8_t *firstFrame = NULL;
    size_t firstLen = 0;
    if ([_videoTrack.codecID isEqualToString:@"V_VP9"] && !_videoTrack.codecPrivateLen) {
        LPMkvPacket peek;
        while (redroom_mkv_next(_demux, _bytes, _fileLen, &peek)) {
            if (peek.track_num == _videoTrack.number && peek.length && peek.offset + peek.length <= _fileLen) {
                firstFrame = _bytes + peek.offset;
                firstLen = (size_t)peek.length;
                break;
            }
        }
        redroom_mkv_seek(_demux, _bytes, _fileLen, 0);
    }
    _videoFmt = CreateVideoFormat(_videoTrack, _bytes, _fileLen, firstFrame, firstLen);
    if (!_videoFmt) { [self close]; return NO; }

    LPMkvTrackInfo *defAudio = nil;
    for (LPMkvTrackInfo *a in auds) if (!defAudio || a.isDefault) defAudio = a;
    if (defAudio) {
        _audioFmt = CreateAudioFormat(defAudio, _bytes, _fileLen);
        if (_audioFmt) _activeAudioTrack = defAudio.number;
    }
    for (LPMkvTrackInfo *s in subs) if (s.isDefault) { _activeSubtitleTrack = s.number; break; }

    _sync = [AVSampleBufferRenderSynchronizer new];
    [_sync addRenderer:_displayLayer];
    if (_audioFmt) {
        _audio = [AVSampleBufferAudioRenderer new];
        _audio.muted = _muted;
        [_sync addRenderer:_audio];
    }
    [_sync setRate:0.0f time:kCMTimeZero];

    _eof = NO;
    _lastVideoPtsNs = 0;
    _generation++;
    [self startPump];
    return YES;
}

- (LPMkvTrackInfo *)trackWithNumber:(uint64_t)num {
    for (LPMkvTrackInfo *t in _allTracks) if (t.number == num) return t;
    return nil;
}

- (void)startPump {
    if (_pumpTimer) { dispatch_source_cancel(_pumpTimer); _pumpTimer = nil; }
    __weak LPMKVEngine *weakSelf = self;
    _pumpTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _demuxQueue);
    dispatch_source_set_timer(_pumpTimer, DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC, 5 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(_pumpTimer, ^{ [weakSelf pumpPackets]; });
    dispatch_resume(_pumpTimer);
}

- (void)pumpPackets {
    if (_closed || !_demux || _eof) return;
    double cur = CMTimeGetSeconds(_sync.currentTime);
    if (!isfinite(cur) || cur < 0) cur = 0;
    int64_t targetAheadNs = (int64_t)((cur + 2.2) * 1e9);

    int burst = 0;
    while (burst < 48 && !_eof && !_closed) {
        BOOL vReady = _displayLayer.isReadyForMoreMediaData;
        BOOL aReady = !_audio || _audio.isReadyForMoreMediaData;
        if (!vReady && !aReady) break;
        if (_lastVideoPtsNs > targetAheadNs && burst > 0) break;

        LPMkvPacket pkt;
        if (!redroom_mkv_next(_demux, _bytes, _fileLen, &pkt)) {
            _eof = YES;
            if (_loop && _playing) {
                dispatch_async(dispatch_get_main_queue(), ^{ [self seekToSeconds:0]; [self play]; });
            }
            break;
        }
        if (!pkt.length || pkt.offset + pkt.length > _fileLen) continue;
        burst++;

        if (pkt.track_num == _videoTrack.number && _videoFmt) {
            _lastVideoPtsNs = pkt.pts_ns;
            CMBlockBufferRef bb = NULL;
            if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, (size_t)pkt.length,
                    kCFAllocatorDefault, NULL, 0, (size_t)pkt.length, 0, &bb) == noErr && bb) {
                CMBlockBufferReplaceDataBytes(_bytes + pkt.offset, bb, 0, (size_t)pkt.length);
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
                        if (att && CFArrayGetCount(att) > 0) {
                            CFMutableDictionaryRef d = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(att, 0);
                            CFDictionarySetValue(d, kCMSampleAttachmentKey_NotSync, kCFBooleanTrue);
                        }
                    }
                    [_displayLayer enqueueSampleBuffer:sb];
                    CFRelease(sb);
                }
                CFRelease(bb);
            }
        } else if (_audio && _audioFmt && pkt.track_num == _activeAudioTrack) {
            CMBlockBufferRef bb = NULL;
            if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, (size_t)pkt.length,
                    kCFAllocatorDefault, NULL, 0, (size_t)pkt.length, 0, &bb) == noErr && bb) {
                CMBlockBufferReplaceDataBytes(_bytes + pkt.offset, bb, 0, (size_t)pkt.length);
                AudioStreamPacketDescription aspd = { .mStartOffset = 0, .mVariableFramesInPacket = 0, .mDataByteSize = (UInt32)pkt.length };
                CMSampleBufferRef sb = NULL;
                CMTime pts = CMTimeMake(pkt.pts_ns, 1000000000);
                if (CMAudioSampleBufferCreateReadyWithPacketDescriptions(kCFAllocatorDefault, bb, _audioFmt,
                        1, pts, &aspd, &sb) == noErr && sb) {
                    [_audio enqueueSampleBuffer:sb];
                    CFRelease(sb);
                }
                CFRelease(bb);
            }
        } else if (_activeSubtitleTrack && pkt.track_num == _activeSubtitleTrack) {
            LPMkvTrackInfo *st = [self trackWithNumber:pkt.track_num];
            BOOL isAss = [st.codecID containsString:@"ASS"] || [st.codecID containsString:@"SSA"];
            NSString *txt = CleanSubtitleBytes(_bytes + pkt.offset, (size_t)pkt.length, isAss);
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
        int64_t landedNs = redroom_mkv_seek(self->_demux, self->_bytes, self->_fileLen, targetNs);
        self->_eof = NO;
        self->_lastVideoPtsNs = landedNs;
        @synchronized (self->_embeddedSubs) { [self->_embeddedSubs removeAllObjects]; }
        [self->_displayLayer flush];
        [self->_audio flush];
        [self->_sync setRate:wasPlaying ? self->_rate : 0.0f time:CMTimeMake(landedNs, 1000000000)];
        [self pumpPackets];
    });
}

- (void)stepFrameForward {
    [self pause];
    double step = (_videoTrack.defaultDurationNs > 0) ? ((double)_videoTrack.defaultDurationNs / 1e9) : (1.0 / 30.0);
    double next = [self currentTime] + step;
    [_sync setRate:0.0f time:CMTimeMakeWithSeconds(next, 1000)];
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
        LPMkvTrackInfo *t = [self trackWithNumber:trackNum];
        if (t && t.kind == 2) {
            self->_audioFmt = CreateAudioFormat(t, self->_bytes, self->_fileLen);
            if (self->_audioFmt) {
                self->_activeAudioTrack = t.number;
                self->_audio = [AVSampleBufferAudioRenderer new];
                self->_audio.muted = self->_muted;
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

- (CGImageRef)copyFrameAtCurrentTime {
    if (_closed || !_bytes || !_videoTrack || !_videoFmt) return NULL;
    double cur = [self currentTime];
    uint64_t h = redroom_mkv_open(_bytes, _fileLen);
    if (!h) return NULL;
    redroom_mkv_seek(h, _bytes, _fileLen, (int64_t)(cur * 1e9));
    LPThumbCtx ctx = { NULL };
    VTDecompressionOutputCallbackRecord cb = { ThumbDecodeCallback, &ctx };
    VTDecompressionSessionRef sess = NULL;
    if (VTDecompressionSessionCreate(kCFAllocatorDefault, _videoFmt, NULL, NULL, &cb, &sess) == noErr && sess) {
        LPMkvPacket pkt;
        int64_t targetNs = (int64_t)(cur * 1e9);
        int count = 0;
        while (count < 120 && redroom_mkv_next(h, _bytes, _fileLen, &pkt)) {
            if (pkt.track_num != _videoTrack.number || !pkt.length || pkt.offset + pkt.length > _fileLen) continue;
            if (count == 0 && !(pkt.flags & 1)) continue;
            count++;
            if (ctx.image) { CGImageRelease(ctx.image); ctx.image = NULL; }
            CMBlockBufferRef bb = NULL;
            if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, NULL, (size_t)pkt.length,
                    kCFAllocatorDefault, NULL, 0, (size_t)pkt.length, 0, &bb) == noErr && bb) {
                CMBlockBufferReplaceDataBytes(_bytes + pkt.offset, bb, 0, (size_t)pkt.length);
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
    redroom_mkv_drop(h);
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
        [_displayLayer flushAndRemoveImage];
        [_sync removeRenderer:_displayLayer atTime:kCMTimeInvalid completionHandler:nil];
        _sync = nil;
    }
    if (_videoFmt) { CFRelease(_videoFmt); _videoFmt = NULL; }
    if (_audioFmt) { CFRelease(_audioFmt); _audioFmt = NULL; }
    if (_demux) { redroom_mkv_drop(_demux); _demux = 0; }
    if (_bytes) { munmap((void *)_bytes, _fileLen); _bytes = NULL; _fileLen = 0; }
    if (_fd >= 0) { close(_fd); _fd = -1; }
    _videoTrack = nil;
    _allTracks = nil;
}
@end

#pragma mark - Unified Pro Video Host View (AVPlayer + Blood MKV Engine)

@implementation LPVideoHostView {
    NSString *_path;
    BOOL _isMKV;
    AVPlayer *_avPlayer;
    AVPlayerLayer *_avLayer;
    id _avEndObs;
    LPMKVEngine *_mkv;
    NSArray<LPSubCue *> *_externalSubs;
    BOOL _externalSubsEnabled;
    BOOL _loop;
    float _speed;
    BOOL _muted;
    BOOL _scrubbing;

    NSView *_videoSurface;
    NSTextField *_subLabel;
    NSView *_hud;
    NSButton *_playBtn;
    NSSlider *_scrubber;
    NSTextField *_timeLabel;
    NSButton *_speedBtn;
    NSButton *_loopBtn;
    NSButton *_tracksBtn;
    NSButton *_muteBtn;
    NSButton *_frameBtn;
    NSTimer *_uiTimer;
    NSTimer *_hideHudTimer;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        _speed = 1.0f;

        _videoSurface = [[NSView alloc] initWithFrame:self.bounds];
        _videoSurface.wantsLayer = YES;
        _videoSurface.layer.backgroundColor = NSColor.blackColor.CGColor;
        [self addSubview:_videoSurface];

        _subLabel = [NSTextField wrappingLabelWithString:@""];
        _subLabel.alignment = NSTextAlignmentCenter;
        _subLabel.font = [NSFont systemFontOfSize:20 weight:NSFontWeightSemibold];
        _subLabel.textColor = NSColor.whiteColor;
        _subLabel.wantsLayer = YES;
        _subLabel.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.65].CGColor;
        _subLabel.layer.cornerRadius = 8;
        _subLabel.hidden = YES;
        [self addSubview:_subLabel];

        // Translucent VLC-grade bottom controls pill
        _hud = [NSView new];
        _hud.wantsLayer = YES;
        _hud.layer.backgroundColor = [NSColor colorWithWhite:0.08 alpha:0.86].CGColor;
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
        _tracksBtn = mkBtn(@"captions.bubble", @"Audio & Subtitles", @selector(showTracksMenu:));
        _muteBtn = mkBtn(@"speaker.wave.2.fill", @"Mute (M)", @selector(toggleMute:));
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
- (NSString *)currentPath { return _path; }

- (void)layout {
    [super layout];
    NSRect b = self.bounds;
    _videoSurface.frame = b;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    if (_avLayer) _avLayer.frame = _videoSurface.bounds;
    if (_mkv) _mkv.displayLayer.frame = _videoSurface.bounds;
    [CATransaction commit];

    CGFloat hw = MIN(680, MAX(360, b.size.width - 44));
    _hud.frame = NSMakeRect(floor(NSMidX(b) - hw / 2), 18, hw, 42);
    _playBtn.frame = NSMakeRect(10, 9, 24, 24);
    CGFloat rx = hw - 10;
    rx -= 26; _frameBtn.frame = NSMakeRect(rx, 9, 24, 24);
    rx -= 28; _muteBtn.frame = NSMakeRect(rx, 9, 24, 24);
    rx -= 28; _tracksBtn.frame = NSMakeRect(rx, 9, 24, 24);
    rx -= 28; _loopBtn.frame = NSMakeRect(rx, 9, 24, 24);
    rx -= 38; _speedBtn.frame = NSMakeRect(rx, 9, 34, 24);
    rx -= 96; _timeLabel.frame = NSMakeRect(rx, 13, 90, 16);
    _scrubber.frame = NSMakeRect(40, 11, MAX(60, rx - 46), 20);

    if (!_subLabel.hidden) {
        CGFloat maxW = MIN(b.size.width - 80, 760);
        NSSize sz = [_subLabel sizeThatFits:NSMakeSize(maxW, 200)];
        CGFloat sw = MIN(maxW, sz.width + 24), sh = sz.height + 10;
        _subLabel.frame = NSMakeRect(floor(NSMidX(b) - sw / 2), 74, sw, sh);
    }
}

- (void)openPath:(NSString *)path {
    [self stop];
    _path = path;
    _isMKV = LPIsMKVPath(path);
    _externalSubs = nil;
    _externalSubsEnabled = NO;
    _speed = 1.0f;
    _speedBtn.title = @"1×";
    _subLabel.hidden = YES;

    // Auto-detect sidecar .srt or .vtt subtitle file next to disk videos.
    if (!LPIsPhotoURI(path)) {
        NSString *stem = path.stringByDeletingPathExtension;
        for (NSString *ext in @[@"srt", @"vtt"]) {
            NSString *cand = [stem stringByAppendingPathExtension:ext];
            if ([NSFileManager.defaultManager fileExistsAtPath:cand]) {
                [self loadSubtitleURL:[NSURL fileURLWithPath:cand]];
                break;
            }
        }
    }

    if (_isMKV) {
        _mkv = [LPMKVEngine new];
        _mkv.loop = _loop;
        _mkv.muted = _muted;
        if ([_mkv openPath:path]) {
            _mkv.displayLayer.frame = _videoSurface.bounds;
            [_videoSurface.layer addSublayer:_mkv.displayLayer];
            [_mkv play];
        } else {
            _mkv = nil;
            LPToast(@"Unsupported MKV/WebM codec");
        }
    } else {
        _avPlayer = [AVPlayer new];
        _avPlayer.muted = _muted;
        _avLayer = [AVPlayerLayer playerLayerWithPlayer:_avPlayer];
        _avLayer.frame = _videoSurface.bounds;
        _avLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        [_videoSurface.layer addSublayer:_avLayer];

        __weak LPVideoHostView *weakSelf = self;
        void (^attachItem)(AVPlayerItem *) = ^(AVPlayerItem *item) {
            LPVideoHostView *s = weakSelf;
            if (!s || ![s->_path isEqual:path] || !item) return;
            [s->_avPlayer replaceCurrentItemWithPlayerItem:item];
            if (s->_avEndObs) [NSNotificationCenter.defaultCenter removeObserver:s->_avEndObs];
            s->_avEndObs = [NSNotificationCenter.defaultCenter addObserverForName:AVPlayerItemDidPlayToEndTimeNotification
                                                                           object:item queue:NSOperationQueue.mainQueue
                                                                       usingBlock:^(NSNotification *n) {
                LPVideoHostView *st = weakSelf;
                if (st && st->_loop) {
                    [st->_avPlayer seekToTime:kCMTimeZero];
                    st->_avPlayer.rate = st->_speed;
                }
            }];
            s->_avPlayer.rate = s->_speed;
        };
        if (LPIsPhotoURI(path)) LPPhotoRequestPlayerItem(path, attachItem);
        else attachItem([AVPlayerItem playerItemWithURL:[NSURL fileURLWithPath:path]]);
    }

    [self showHudTemporarily];
    __weak LPVideoHostView *weakSelf = self;
    _uiTimer = [NSTimer scheduledTimerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *t) {
        [weakSelf updateUI];
    }];
    self.needsLayout = YES;
}

- (void)stop {
    [_uiTimer invalidate]; _uiTimer = nil;
    [_hideHudTimer invalidate]; _hideHudTimer = nil;
    if (_avEndObs) { [NSNotificationCenter.defaultCenter removeObserver:_avEndObs]; _avEndObs = nil; }
    [_avPlayer pause];
    [_avPlayer replaceCurrentItemWithPlayerItem:nil];
    _avPlayer = nil;
    [_avLayer removeFromSuperlayer];
    _avLayer = nil;
    if (_mkv) { [_mkv close]; [_mkv.displayLayer removeFromSuperlayer]; _mkv = nil; }
    _subLabel.hidden = YES;
    _path = nil;
}

- (double)durationSeconds {
    if (_mkv) return _mkv.duration;
    CMTime d = _avPlayer.currentItem.duration;
    double sec = CMTIME_IS_NUMERIC(d) ? CMTimeGetSeconds(d) : 0.0;
    return isfinite(sec) && sec > 0 ? sec : 0.0;
}

- (double)currentSeconds {
    if (_mkv) return [_mkv currentTime];
    CMTime t = _avPlayer.currentTime;
    double sec = CMTIME_IS_NUMERIC(t) ? CMTimeGetSeconds(t) : 0.0;
    return isfinite(sec) && sec >= 0 ? sec : 0.0;
}

- (BOOL)isCurrentlyPlaying {
    return _mkv ? [_mkv isPlaying] : (_avPlayer.rate > 0.0f);
}

- (void)updateUI {
    double cur = [self currentSeconds], dur = [self durationSeconds];
    if (!_scrubbing && dur > 0) {
        _scrubber.maxValue = dur;
        _scrubber.doubleValue = MIN(dur, cur);
    }
    _timeLabel.stringValue = [NSString stringWithFormat:@"%@ / %@", LPFormatDuration(cur), LPFormatDuration(dur)];
    _playBtn.image = LPSymbol([self isCurrentlyPlaying] ? @"pause.fill" : @"play.fill");

    // Subtitle lookup
    int64_t ms = (int64_t)(cur * 1000.0);
    NSString *subText = @"";
    if (_externalSubsEnabled && _externalSubs.count) {
        for (LPSubCue *c in _externalSubs) {
            if (ms >= c.startMs && ms <= c.endMs) { subText = c.text; break; }
            if (c.startMs > ms) break;
        }
    } else if (_mkv && _mkv.activeSubtitleTrack) {
        subText = [_mkv embeddedSubtitleAtMs:ms];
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
        if (_mkv) [_mkv pause]; else [_avPlayer pause];
    } else {
        double cur = [self currentSeconds], dur = [self durationSeconds];
        if (dur > 0 && cur >= dur - 0.15) [self seekTo:0];
        if (_mkv) [_mkv play]; else _avPlayer.rate = _speed;
    }
    [self updateUI];
    [self showHudTemporarily];
}

- (void)seekTo:(double)seconds {
    double dur = [self durationSeconds];
    double target = dur > 0 ? MAX(0, MIN(dur, seconds)) : MAX(0, seconds);
    if (_mkv) [_mkv seekToSeconds:target];
    else [_avPlayer seekToTime:CMTimeMakeWithSeconds(target, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    [self updateUI];
}

- (void)scrubMoved:(NSSlider *)slider {
    NSEvent *ev = NSApp.currentEvent;
    _scrubbing = (ev.type == NSEventTypeLeftMouseDragged || ev.type == NSEventTypeLeftMouseDown);
    [self seekTo:slider.doubleValue];
    [self showHudTemporarily];
}

- (void)applySpeed:(float)next {
    _speed = MAX(0.25f, MIN(4.0f, next));
    _speedBtn.title = (fabsf(_speed - roundf(_speed)) < 0.01f)
        ? [NSString stringWithFormat:@"%.0f×", _speed]
        : [NSString stringWithFormat:@"%.2g×", _speed];
    if (_mkv) _mkv.rate = _speed;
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
    if (_mkv) _mkv.loop = _loop;
    _loopBtn.contentTintColor = _loop ? NSColor.controlAccentColor : NSColor.secondaryLabelColor;
    LPToast(_loop ? @"Loop on" : @"Loop off");
}

- (void)toggleMute:(id)sender {
    _muted = !_muted;
    if (_mkv) _mkv.muted = _muted;
    else _avPlayer.muted = _muted;
    _muteBtn.image = LPSymbol(_muted ? @"speaker.slash.fill" : @"speaker.wave.2.fill");
    LPToast(_muted ? @"Muted" : @"Unmuted");
}

- (void)grabFrame:(id)sender {
    if (_path.length) LPGrabVideoFrame(host, _path);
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
    if (_mkv) {
        if (_mkv.audioTracks.count) {
            NSMenuItem *h = [[NSMenuItem alloc] initWithTitle:@"Audio Tracks" action:NULL keyEquivalent:@""];
            h.enabled = NO; [menu addItem:h];
            for (LPMkvTrackInfo *a in _mkv.audioTracks) {
                NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:a.displayLabel action:@selector(pickAudio:) keyEquivalent:@""];
                it.target = self; it.representedObject = @(a.number);
                it.state = (a.number == _mkv.activeAudioTrack) ? NSControlStateValueOn : NSControlStateValueOff;
                [menu addItem:it];
            }
            [menu addItem:NSMenuItem.separatorItem];
        }
        NSMenuItem *sh = [[NSMenuItem alloc] initWithTitle:@"Subtitles" action:NULL keyEquivalent:@""];
        sh.enabled = NO; [menu addItem:sh];
        NSMenuItem *off = [[NSMenuItem alloc] initWithTitle:@"Off" action:@selector(pickSub:) keyEquivalent:@""];
        off.target = self; off.representedObject = @0;
        off.state = (!_externalSubsEnabled && _mkv.activeSubtitleTrack == 0) ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:off];
        for (LPMkvTrackInfo *s in _mkv.subtitleTracks) {
            NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:s.displayLabel action:@selector(pickSub:) keyEquivalent:@""];
            it.target = self; it.representedObject = @(s.number);
            it.state = (!_externalSubsEnabled && s.number == _mkv.activeSubtitleTrack) ? NSControlStateValueOn : NSControlStateValueOff;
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
        ext.target = self;
        ext.state = _externalSubsEnabled ? NSControlStateValueOn : NSControlStateValueOff;
        [menu addItem:ext];
    }
    NSMenuItem *load = [[NSMenuItem alloc] initWithTitle:@"Load Subtitle File (.srt / .vtt)…" action:@selector(openSubtitlePanel:) keyEquivalent:@""];
    load.target = self;
    [menu addItem:load];
    [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0, sender.bounds.size.height + 6) inView:sender];
}

- (void)pickAudio:(NSMenuItem *)it { [_mkv selectAudioTrack:[it.representedObject unsignedLongLongValue]]; }
- (void)pickSub:(NSMenuItem *)it {
    _externalSubsEnabled = NO;
    [_mkv selectSubtitleTrack:[it.representedObject unsignedLongLongValue]];
    [self updateUI];
}
- (void)pickAVAudio:(NSMenuItem *)it {
    NSArray *pair = it.representedObject;
    [_avPlayer.currentItem selectMediaOption:pair[1] inMediaSelectionGroup:pair[0]];
}
- (void)toggleExtSubs:(id)sender {
    _externalSubsEnabled = !_externalSubsEnabled;
    if (_externalSubsEnabled && _mkv) [_mkv selectSubtitleTrack:0];
    [self updateUI];
}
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
    __weak LPVideoHostView *weakSelf = self;
    _hideHudTimer = [NSTimer scheduledTimerWithTimeInterval:2.6 repeats:NO block:^(NSTimer *t) {
        LPVideoHostView *s = weakSelf;
        if (s && [s isCurrentlyPlaying]) s->_hud.animator.alphaValue = 0.0;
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
    // Comma (43) / Period (47): frame-by-frame step
    if (!flags && kc == 43) {
        if (_mkv) [self seekTo:MAX(0, [self currentSeconds] - 1.0/30.0)];
        else { [_avPlayer pause]; [_avPlayer.currentItem stepByCount:-1]; }
        [self updateUI];
        return YES;
    }
    if (!flags && kc == 47 && !LPIsPhotoURI(_path)) {
        if (_mkv) [_mkv stepFrameForward];
        else { [_avPlayer pause]; [_avPlayer.currentItem stepByCount:1]; }
        [self updateUI];
        return YES;
    }
    // [ (33) / ] (30): playback speed down / up
    if (!flags && kc == 33) { [self applySpeed:_speed <= 0.5f ? 0.25f : _speed - 0.25f]; return YES; }
    if (!flags && kc == 30) { [self applySpeed:_speed + 0.25f]; return YES; }
    // M (46): mute
    if (!flags && kc == 46) { [self toggleMute:nil]; return YES; }
    return NO;
}

- (CGImageRef)copyCurrentFrameImage {
    if (_mkv) return [_mkv copyFrameAtCurrentTime];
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

#pragma mark - Grab Still Frame & Lossless Video Trim

void LPGrabVideoFrame(LPHost *target, NSString *path) {
    if (!path.length || !LPIsVideoPath(path)) return;
    CGImageRef cg = [target.pane.canvas.videoHost copyCurrentFrameImage];
    if (!cg && !LPIsPhotoURI(path)) {
        if (LPIsMKVPath(path)) {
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
    if (!LPIsPhotoURI(path)) panel.directoryURL = [NSURL fileURLWithPath:path.stringByDeletingLastPathComponent];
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
    if (!LPCanReadDiskFile(path) || !LPIsVideoPath(path) || LPIsMKVPath(path)) return;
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
