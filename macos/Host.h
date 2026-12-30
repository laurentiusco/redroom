#import <AppKit/AppKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>

// Blood [u8] slices are never NUL-terminated and are only valid for the call.
#define TEXT(arg) const uint8_t *arg, size_t arg##Length
#define STRING(arg) [[NSString alloc] initWithBytes:arg length:arg##Length encoding:NSUTF8StringEncoding]
#define UTF8(s) (const uint8_t *)(s).UTF8String, [(s) lengthOfBytesUsingEncoding:NSUTF8StringEncoding]

typedef struct {
    double width, height, pixelsX, pixelsY, scale, current, minimum, target;
    int64_t percent, fitted;
} LPLens;

extern bool loupe_event(uint64_t handle, TEXT(action), TEXT(data), int64_t number);
extern void loupe_zoom(LPLens *lens, TEXT(command), double amount);
extern int64_t loupe_swipe(double dx, double dy);
extern int64_t loupe_orientation(int64_t current, bool clockwise);

NSData *LPEncodePaths(NSArray<NSString *> *paths);
NSArray<NSString *> *LPDecodePaths(const uint8_t *bytes, size_t length);
bool LPEvent(NSString *command, NSString *value, int64_t number);
bool LPEventData(NSString *command, NSData *data, int64_t number);
void LPToast(NSString *text);
void LPZoomLabel(NSString *text);
void LPHover(BOOL inside);
NSMenu *LPContextMenu(NSString *path);
void LPOpen(NSArray<NSURL *> *urls);
void LPStopWatch(void);

@interface LPImage : NSObject
@property NSImage *image;
@property NSSize pixels;
@end

BOOL LPIsPhotoURI(NSString *path);
int64_t LPPhotoKind(NSString *path);
NSString *LPPhotoSourceTitle(NSString *root);
NSString *LPPhotoTitle(NSString *uri, BOOL fetchFilename);
void LPPhotoScan(NSString *source, uint64_t limit, int64_t generation, bool (^isCurrent)(void));
LPImage *LPPhotoDecode(NSString *uri, BOOL full);
NSData *LPPhotoMetadata(NSString *uri);
void LPPhotoCopy(NSString *uri);
void LPPhotoShare(NSString *uri, NSView *anchor);
void LPPhotoDelete(NSString *uri);
void LPPhotoWatch(void);
void LPPhotoStopWatch(void);
void LPPhotoPopulateMenu(NSMenu *menu);

LPImage *LPDecodeData(NSData *data, NSString *uti);
NSData *LPPackPhotoMetadata(NSString *uri, NSString *name, NSData *rawData, NSString *uti,
                            NSUInteger pixelWidth, NSUInteger pixelHeight,
                            NSDate *created, NSDate *modified,
                            BOOL hasGPS, double lat, double lon);

@interface LPImages : NSObject
- (id)request:(NSString *)path full:(BOOL)full priority:(NSOperationQueuePriority)priority
   completion:(void (^)(LPImage *))completion;
- (void)cancelThumbnail:(NSString *)path token:(id)token;
- (LPImage *)cached:(NSString *)path full:(BOOL)full;
- (void)invalidate:(NSString *)path;
- (void)keepFull:(NSArray<NSString *> *)paths;
@end

@interface LPCanvas : NSScrollView
@property NSString *path;
@property NSImageView *photo;
- (void)show:(LPImage *)image path:(NSString *)path fade:(BOOL)fade;
- (void)adjust:(NSString *)action amount:(double)amount event:(NSEvent *)event;
@end
