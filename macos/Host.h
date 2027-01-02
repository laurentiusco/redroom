#import <AppKit/AppKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <stdatomic.h>

// Blood [u8] slices are never NUL-terminated and are only valid for the call.
#define TEXT(arg) const uint8_t *arg, size_t arg##Length
#define STRING(arg) [[NSString alloc] initWithBytes:arg length:arg##Length encoding:NSUTF8StringEncoding]
#define UTF8(s) (const uint8_t *)(s).UTF8String, [(s) lengthOfBytesUsingEncoding:NSUTF8StringEncoding]
#define LP_DIRECT __attribute__((objc_direct))
#define LP_DIRECT_MEMBERS __attribute__((objc_direct_members))

// Bitmask matching src/platform.blood CTRL_* constants.
enum {
    LP_CTRL_PLAYING   = 1ULL << 0,
    LP_CTRL_RECURSIVE = 1ULL << 1,
    LP_CTRL_INFO      = 1ULL << 2,
    LP_CTRL_REVERSE   = 1ULL << 3,
    LP_CTRL_HUD       = 1ULL << 4,
    LP_CTRL_LOCK_ZOOM = 1ULL << 5,
    LP_CTRL_GRID      = 1ULL << 6,
};

typedef struct {
    double width, height, pixelsX, pixelsY, scale, current, minimum, target;
    int64_t percent, fitted;
} LPLens;

typedef struct {
    uint64_t track_num;
    int64_t pts_ns;
    int64_t duration_ns;
    uint64_t offset;
    uint64_t length;
    uint32_t flags;
} LPMkvPacket;

typedef struct {
    uint64_t video_bps;
    uint32_t audio_bps;
    uint32_t audio_channels;
    uint32_t audio_sample_rate;
    uint32_t out_width;
    uint32_t out_height;
    uint32_t max_fps;
} LPVideoCompressPlan;

extern uint64_t redroom_new_viewer(void);
extern void redroom_drop_viewer(uint64_t handle);
extern bool redroom_event(uint64_t handle, TEXT(action), TEXT(data), int64_t number);
extern void redroom_zoom(LPLens *lens, TEXT(command), double amount);
extern int64_t redroom_swipe(double dx, double dy);
extern int64_t redroom_orientation(int64_t current, bool clockwise);
extern int64_t redroom_flip_orientation(int64_t current, bool horizontal);

extern uint64_t redroom_media_open(const uint8_t *data, size_t dataLength);
extern uint64_t redroom_media_info(uint64_t handle, const uint8_t *data, size_t dataLength, uint8_t *out, size_t outLength);
extern bool redroom_media_next(uint64_t handle, const uint8_t *data, size_t dataLength, LPMkvPacket *pkt, uint8_t *scratch, size_t scratchLength);
extern int64_t redroom_media_seek(uint64_t handle, const uint8_t *data, size_t dataLength, int64_t target_ns);
extern uint64_t redroom_media_cues(uint64_t handle, uint8_t *out, size_t outLength);
extern void redroom_media_drop(uint64_t handle);
extern uint64_t redroom_parse_subtitles(const uint8_t *data, size_t dataLength, uint8_t *out, size_t outLength);
extern uint64_t redroom_clean_subtitle(const uint8_t *raw, size_t rawLength, bool is_ass, uint8_t *out, size_t outLength);
extern void redroom_plan_video_compress(uint64_t target_bytes, double duration_sec, uint32_t src_w, uint32_t src_h, uint32_t flags, LPVideoCompressPlan *out);
extern void redroom_adjust_video_plan(LPVideoCompressPlan *plan, uint64_t target_bytes, uint64_t actual_bytes);

BOOL LPRemuxFileToMP4Sync(NSString *srcPath, NSURL *dstURL);
BOOL LPTranscodeDemuxedVideoToMP4(NSString *srcPath, NSURL *dstURL, LPVideoCompressPlan plan, BOOL hevc);

NSData *LPEncodePaths(NSArray<NSString *> *paths);
NSArray<NSString *> *LPDecodePaths(const uint8_t *bytes, size_t length);
bool LPEvent(NSString *command, NSString *value, int64_t number);
bool LPEventData(NSString *command, NSData *data, int64_t number);
static inline void LPHaptic(NSHapticFeedbackPattern pattern) {
    [NSHapticFeedbackManager.defaultPerformer performFeedbackPattern:pattern
                                                     performanceTime:NSHapticFeedbackPerformanceTimeNow];
}

void LPToast(NSString *text);
NSString *LPS(const char *s);
void LPToastC(const char *s);
void LPToastColor(NSColor *color, NSString *text);
void LPSetDockProgress(double fraction);
void LPSetWindowCinemaChrome(NSWindow *window, BOOL visible);
void LPZoomLabel(NSString *text);
void LPHover(BOOL inside);
NSMenu *LPContextMenu(NSString *path);
NSMenu *LPContextMenuForPaths(NSArray<NSString *> *paths);
NSMenu *LPFolderContextMenu(NSArray<NSString *> *paths, NSString *title);
NSArray<NSString *> *LPExpandURLsToMediaPaths(NSArray<NSURL *> *urls, BOOL recursive, uint64_t limit);
void LPOpen(NSArray<NSURL *> *urls);
void LPStopWatch(void);

LP_DIRECT_MEMBERS
@interface LPImage : NSObject
@property (nonatomic) NSImage *image;
@property (nonatomic) NSSize pixels;
@property (nonatomic) NSArray<NSImage *> *frames;
@property (nonatomic) NSArray<NSNumber *> *delays;
@property (nonatomic) BOOL isVideo;
@property (nonatomic) double duration;
@end

BOOL LPIsPhotoURI(NSString *path);
BOOL LPIsVideoPath(NSString *path);
BOOL LPIsAudioPath(NSString *path);
BOOL LPIsMediaPlaybackPath(NSString *path);
BOOL LPIsDemuxedPath(NSString *path);
BOOL LPIsMKVPath(NSString *path);
BOOL LPIsStreamURL(NSString *path);
BOOL LPIsSVGPath(NSString *path);
BOOL LPCanReadDiskFile(NSString *path);
BOOL LPCanModifyDiskFile(NSString *path);
BOOL LPCanRotatePath(NSString *path);
BOOL LPCanCropPath(NSString *path);
BOOL LPCanStripPath(NSString *path);
BOOL LPPhotoIsLive(NSString *uri);
BOOL LPPhotoIsFavorite(NSString *uri);
BOOL LPPhotoCanFavorite(NSString *uri);
BOOL LPPhotoCanDelete(NSString *uri);
void LPPhotoDeleteMany(NSArray<NSString *> *uris);
void LPPhotoToggleFavoriteMany(NSArray<NSString *> *uris);
void LPPhotoShareMany(NSArray<NSString *> *uris, NSView *anchor);
int64_t LPPhotoKind(NSString *path);
NSString *LPPhotoSourceTitle(NSString *root);
NSString *LPPhotoTitle(NSString *uri, BOOL fetchFilename);
void LPPhotoScan(NSString *source, uint64_t limit, int64_t generation, bool (^isCurrent)(void));
LPImage *LPPhotoDecode(NSString *uri, BOOL full);
void LPPhotoRequestPlayerItem(NSString *uri, void (^completion)(AVPlayerItem *item));
void LPPhotoRequestLiveVideo(NSString *uri, void (^completion)(AVPlayerItem *item));
NSData *LPPhotoMetadata(NSString *uri);
void LPPhotoCopy(NSString *uri);
void LPPhotoShare(NSString *uri, NSView *anchor);
void LPPhotoDelete(NSString *uri);
void LPPhotoToggleFavorite(NSString *uri);
void LPPhotoPopulateMenu(NSMenu *menu);

LPImage *LPDecodeData(NSData *data, NSString *uti);
NSData *LPPackPhotoMetadata(NSString *uri, NSString *name, NSData *rawData, NSString *uti,
                            NSUInteger pixelWidth, NSUInteger pixelHeight,
                            NSDate *created, NSDate *modified,
                            BOOL hasGPS, double lat, double lon);
void LPComputeHistogram(NSImage *image, void (^completion)(NSData *bins));
NSString *LPFormatDuration(double seconds);

LP_DIRECT_MEMBERS
@interface LPImages : NSObject
- (id)request:(NSString *)path full:(BOOL)full priority:(NSOperationQueuePriority)priority
   completion:(void (^)(LPImage *))completion;
- (void)cancelThumbnail:(NSString *)path token:(id)token;
- (LPImage *)cached:(NSString *)path full:(BOOL)full;
- (void)invalidate:(NSString *)path;
- (void)keepFull:(NSArray<NSString *> *)paths;
@end

LPImage *LPDecodeMKVThumb(NSString *path);
LPImage *LPDecodeAudioThumb(NSString *path);
BOOL LPMKVProbeDimensions(NSString *path, NSUInteger *outW, NSUInteger *outH, double *outDuration, NSString **outCodec);

LP_DIRECT_MEMBERS
@interface LPVideoHostView : NSView
@property (nonatomic, readonly) BOOL playingVideo;
@property (nonatomic, readonly) BOOL isAudioOnly;
@property (nonatomic, readonly) NSString *currentPath;
@property (nonatomic, readonly) CGFloat zoomScale;
@property (nonatomic) BOOL compactMode;
@property (nonatomic) BOOL startMuted;
- (void)openPath:(NSString *)path;
- (void)openStreamURL:(NSURL *)url;
- (void)stop;
- (BOOL)handleKeyEvent:(NSEvent *)event;
- (BOOL)loadSubtitleURL:(NSURL *)url;
- (void)triggerAirPlayOrRemux;
- (void)resetAirPlayConnection:(id)sender;
- (BOOL)hasActiveHlsOrAirPlay;
- (void)togglePictureInPicture;
- (void)toggleLoop:(id)sender;
- (BOOL)isLooping;
- (float)currentSpeed;
- (void)setPlaybackSpeed:(float)speed;
- (void)cycleABLoop;
- (void)cycleAspectRatio;
- (void)rotatePreview90;
- (void)fitWindowToVideo;
- (void)toggleTrimMode;
- (void)jumpChapter:(NSInteger)delta;
- (void)adjustSubtitleDelay:(double)deltaSeconds;
- (void)cycleSubtitleSize;
- (void)presentOnlineSubtitleSearch;
- (void)onOnlineSubtitlesToggled:(BOOL)enabled;
- (BOOL)isAirPlayCasting;
- (BOOL)isChromecastCasting;
- (BOOL)hasAirPlayRoutes;
- (void)castPhotoImage:(NSImage *)image path:(NSString *)path openPicker:(BOOL)openPicker;
- (void)castPhotoToChromecast:(NSImage *)image path:(NSString *)path device:(id)device;
- (void)presentChromecastPickerFromView:(NSView *)anchor;
- (void)stopChromecastCasting;
- (void)detachLocalVideoKeepingAirPlay;
- (void)adjustZoom:(NSString *)command amount:(double)amount;
- (void)setPlaybackPlaying:(BOOL)playing;
- (void)setMutedState:(BOOL)muted;
- (BOOL)isMutedState;
- (BOOL)isPlayingState;
- (double)currentPlaybackTime;
- (void)seekToPlaybackTime:(double)seconds;
- (void)activateAsMediaFocus;
- (CGImageRef)copyCurrentFrameImage CF_RETURNS_RETAINED;
- (void)toggleLiveTextOnPausedFrame;
- (void)setCinemaChromeVisible:(BOOL)visible;
@end

LP_DIRECT_MEMBERS
@interface LPCanvas : NSScrollView
@property (nonatomic) NSString *path;
@property (nonatomic) NSImageView *photo;
@property (nonatomic) LPVideoHostView *videoHost;
@property (nonatomic) BOOL zoomLocked;
- (void)show:(LPImage *)image path:(NSString *)path fade:(BOOL)fade;
- (void)showVideo:(NSString *)path;
- (void)playLivePhoto:(BOOL)active;
- (void)stopMedia;
- (void)adjust:(NSString *)action amount:(double)amount event:(NSEvent *)event;
- (BOOL)copyLiveTextSelectionIfAny;
- (void)toggleLiveTextHighlight;
@end
