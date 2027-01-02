#import "Host.h"
#import <CoreServices/CoreServices.h>

@class LPHost;

LP_DIRECT_MEMBERS
@interface LPSidebar : NSTableView
@property (nonatomic, weak) LPHost *owner;
@property (nonatomic) NSTextField *footer;
@property (nonatomic) LPImages *images;
@property (nonatomic) NSMutableArray *rows;
@property (nonatomic, readonly) NSUInteger photoCount;
- (void)resetRows;
- (void)addGroup:(NSString *)title count:(uint64_t)count;
- (void)addPhoto:(NSString *)path;
- (NSInteger)rowForPhoto:(NSUInteger)index;
- (NSString *)pathForPhoto:(NSUInteger)index;
- (void)selectPhoto:(NSUInteger)index;
- (void)syncSelection:(NSIndexSet *)indices;
@end

LP_DIRECT_MEMBERS
@interface LPGridView : NSScrollView
@property (nonatomic, weak) LPHost *owner;
@property (nonatomic) LPImages *images;
@property (nonatomic) CGFloat itemSize;
@property (nonatomic) NSInteger selectedIndex;
- (void)reloadFromRows:(NSArray *)rows photoCount:(NSUInteger)count;
- (void)reloadPhoto:(NSString *)path;
- (void)selectPhoto:(NSUInteger)index;
- (void)syncSelection:(NSIndexSet *)indices;
- (BOOL)handleKeyCode:(unsigned short)keyCode;
- (void)scaleTiles:(CGFloat)factor;
@end

LP_DIRECT_MEMBERS
@interface LPCropView : NSView
@property (nonatomic, weak) LPHost *owner;
@property (nonatomic) NSString *path;
@property (nonatomic) CGImageRef sourceCG;
@property (nonatomic, copy) void (^onFinish)(BOOL changed);
- (void)beginForPath:(NSString *)path image:(NSImage *)image;
@end

LP_DIRECT_MEMBERS
@interface LPCompareView : NSView
@property (nonatomic, weak) LPHost *owner;
@property (nonatomic, readonly) BOOL active;
@property (nonatomic, readonly) NSUInteger tileCount;
- (void)showPaths:(NSArray<NSString *> *)paths images:(LPImages *)images;
- (void)closeCompare;
- (void)closeTileAtIndex:(NSUInteger)idx;
- (void)adjustZoom:(NSString *)command;
- (BOOL)handleKeyEvent:(NSEvent *)event;
@end

LP_DIRECT_MEMBERS
@interface LPHistogramView : NSView
- (void)updateWithBins:(NSData *)bins;
@end

LP_DIRECT_MEMBERS
@interface LPPane : NSView
@property (nonatomic, weak) LPHost *owner;
@property (nonatomic) LPCanvas *canvas;
@property (nonatomic) LPGridView *grid;
@property (nonatomic) LPCropView *cropOverlay;
@property (nonatomic) LPCompareView *compareView;
@property (nonatomic) NSView *bulkBar;
@property (nonatomic) NSTextField *bulkLabel;
@property (nonatomic) NSView *empty;
@property (nonatomic) NSProgressIndicator *progress;
@property (nonatomic) NSTextField *toast;
@property (nonatomic) NSTextField *hud;
@property (nonatomic) NSView *hudPill;
@property (nonatomic) NSView *searchBar;
@property (nonatomic) NSTextField *searchField;
@property (nonatomic) NSTextField *searchCount;
@property (nonatomic) NSButton *liveBadge;
@property (nonatomic) NSButton *previous, *next;
@property (nonatomic) NSTimer *hideToast, *hideArrows;
@property (nonatomic) BOOL playing;
@property (nonatomic) BOOL arrowsVisible;
@property (nonatomic) BOOL gridVisible;
@property (nonatomic) BOOL hudVisible;
@property (nonatomic) BOOL searchVisible;
@property (nonatomic) BOOL cropVisible;
@property (nonatomic) BOOL compareVisible;
@property (nonatomic) NSString *backgroundMode;
- (void)updateArrows:(NSInteger)index count:(NSInteger)count;
- (void)setGridMode:(BOOL)enabled;
- (void)setSearchMode:(BOOL)visible;
- (void)setHudText:(NSString *)text;
- (void)applyBackground:(NSString *)mode;
- (void)updateLiveBadge:(BOOL)isLive;
- (void)updateBulkBar:(NSArray<NSString *> *)paths;
- (void)beginCrop:(NSString *)path;
- (void)endCrop;
- (void)beginCompare:(NSArray<NSString *> *)paths;
- (void)endCompare;
- (void)showExportChipForURL:(NSURL *)fileURL summary:(NSString *)summary;
- (void)dismissExportChip;
- (BOOL)exportChipVisible;
- (void)toggleShortcutSheet;
- (void)dismissShortcutSheet;
- (BOOL)shortcutSheetVisible;
- (void)setLiveTextBadgeAvailable:(BOOL)available active:(BOOL)active;
@end

LP_DIRECT_MEMBERS
@interface LPHost : NSObject {
@public
    _Atomic int64_t _scanGen;
}
@property (nonatomic) uint64_t handle;
@property (nonatomic) NSWindow *window;
@property (nonatomic) NSSplitViewController *split;
@property (nonatomic) NSSplitViewItem *sidebar, *inspector;
@property (nonatomic) NSTextView *info;
@property (nonatomic) LPHistogramView *histogram;
@property (nonatomic) LPSidebar *table;
@property (nonatomic) LPPane *pane;
@property (nonatomic) LPImages *images;
@property (nonatomic) NSString *subtitle;
@property (nonatomic) NSString *current;
@property (nonatomic) NSMutableIndexSet *selectedIndices;
@property (nonatomic) NSInteger selectionAnchor;
@property (nonatomic) NSMutableArray<NSString *> *order;
@property (nonatomic) NSMutableDictionary<NSString *, NSButton *> *buttons;
@property (nonatomic) NSMutableDictionary<NSString *, NSToolbarItem *> *toolbarItems;
@property (nonatomic) NSTimer *timer;
@property (nonatomic) FSEventStreamRef watchStream;
@property (nonatomic) id photoObserver;
@property (nonatomic) BOOL sidebarWasCollapsedBeforeGrid;
@property (nonatomic) BOOL openedSingleFile;
@property (nonatomic) BOOL ownsHandle;
- (void)prepareWindow:(BOOL)buildMenus;
- (BOOL)dispatch:(NSString *)command value:(NSString *)value number:(int64_t)number;
- (BOOL)dispatchData:(NSString *)command data:(NSData *)data number:(int64_t)number;
- (void)openURLs:(NSArray<NSURL *> *)urls;
- (void)stopWatch;
- (NSArray<NSString *> *)selectedPaths;
- (void)setSingleSelection:(NSUInteger)index;
- (void)modifySelectionAt:(NSUInteger)index modifiers:(NSEventModifierFlags)flags;
- (void)selectAllPhotos;
- (void)clearMultiSelection;
- (void)syncSelectionUI;
@end

@interface LPHost (Actions)
- (void)send:(id)sender;
@end

LP_DIRECT_MEMBERS
@interface LPHost (Window)
- (void)buildWindow;
@end
LP_DIRECT_MEMBERS
@interface LPHost (Menus)
- (void)attachToolbar;
@end

LP_DIRECT_MEMBERS
@interface LPApp : NSObject
@property (nonatomic) NSMutableArray<LPHost *> *windows;
@property (nonatomic, weak) LPHost *active;
@property (nonatomic) NSMutableDictionary<NSString *, NSMenu *> *menus;
@property (nonatomic) NSMutableDictionary<NSString *, NSMenuItem *> *commands;
- (LPHost *)spawnWindowWithHandle:(uint64_t)handle ownsHandle:(BOOL)owns cascade:(BOOL)cascade;
@end

@interface LPApp (Actions)
- (void)send:(id)sender;
@end

extern LPHost *host;
extern LPApp *appDelegate;
NSImage *LPSymbol(NSString *symbol);
BOOL LPRunOnHost(LPHost *target, BOOL (^block)(void));
void LPPhotoWatchHost(LPHost *target);
void LPPhotoStopWatchHost(LPHost *target);
int64_t LPNextScanGen(LPHost *target, int64_t gen);
int64_t LPCurrentScanGen(LPHost *target);

void LPOcrImage(LPHost *target, NSString *path);
void LPCopySubject(LPHost *target, NSString *path);
void LPPickScreenColor(LPHost *target);
void LPShowExportResultChip(LPHost *target, NSURL *fileURL, NSString *summary);
void LPStripMetadataPaths(LPHost *target, NSArray<NSString *> *paths);
void LPSetWallpaper(LPHost *target, NSString *path);
void LPPresentConvertSheet(LPHost *target, NSArray<NSString *> *paths);
void LPPresentCompressSheet(LPHost *target, NSArray<NSString *> *paths);
BOOL LPCompressImageToTarget(NSString *srcPath, NSURL *dstURL, NSString *uti, uint64_t targetBytes, BOOL stripMeta, uint64_t *outFinalBytes);
BOOL LPCompressVideoToTarget(NSString *srcPath, NSURL *dstURL, uint64_t targetBytes, BOOL hevc, BOOL muteAudio, void (^progress)(double), uint64_t *outFinalBytes);
void LPPresentBatchRenameSheet(LPHost *target, NSArray<NSString *> *paths);
void LPTransferPathsToFolder(LPHost *target, NSArray<NSString *> *paths, BOOL move);
void LPPresentDefaultViewerPrompt(LPHost *target, BOOL automatic);
void LPInstallFinderQuickActions(LPHost *target);
void LPToastOnHost(LPHost *target, NSString *text);
void LPToastCOnHost(LPHost *target, const char *text);
void LPToastOnHostMain(LPHost *target, NSString *text);
void LPToastCOnHostMain(LPHost *target, const char *text);
void LPToastAndChangeOnHostMain(LPHost *target, NSString *text, BOOL changed);
void LPUpdateToolbarForContext(LPHost *target);
void LPGrabVideoFrame(LPHost *target, NSString *path);
void LPRemuxToMP4(LPHost *target, NSString *path);
void LPPresentOpenURLSheet(LPHost *target);
void LPCheckForUpdates(LPHost *target, BOOL userInitiated);
BOOL LPAutoCheckUpdatesEnabled(void);
void LPToggleAutoCheckUpdates(LPHost *target);
BOOL LPParseAppcastData(NSData *xmlData, NSString **outVersion, NSString **outBuild, NSString **outMinOS,
                        NSString **outURL, NSString **outSha256, uint64_t *outLength, NSString **outNotes);
