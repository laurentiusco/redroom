#import "Host.h"
#import <CoreServices/CoreServices.h>

@class LPHost;

@interface LPSidebar : NSTableView <NSTableViewDelegate, NSTableViewDataSource>
@property (weak) LPHost *owner;
@property NSTextField *footer;
@property LPImages *images;
@property NSMutableArray *rows;
@property (readonly) NSUInteger photoCount;
- (void)resetRows;
- (void)addGroup:(NSString *)title count:(uint64_t)count;
- (void)addPhoto:(NSString *)path;
- (NSInteger)rowForPhoto:(NSUInteger)index;
- (NSString *)pathForPhoto:(NSUInteger)index;
- (void)selectPhoto:(NSUInteger)index;
- (void)syncSelection:(NSIndexSet *)indices;
@end

@interface LPGridView : NSScrollView <NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout>
@property (weak) LPHost *owner;
@property LPImages *images;
@property CGFloat itemSize;
@property NSInteger selectedIndex;
- (void)reloadFromRows:(NSArray *)rows photoCount:(NSUInteger)count;
- (void)reloadPhoto:(NSString *)path;
- (void)selectPhoto:(NSUInteger)index;
- (void)syncSelection:(NSIndexSet *)indices;
- (BOOL)handleKeyCode:(unsigned short)keyCode;
- (void)scaleTiles:(CGFloat)factor;
@end

@interface LPCropView : NSView
@property (weak) LPHost *owner;
@property NSString *path;
@property CGImageRef sourceCG;
@property (copy) void (^onFinish)(BOOL changed);
- (void)beginForPath:(NSString *)path image:(NSImage *)image;
@end

@interface LPCompareView : NSView
@property (weak) LPHost *owner;
@property (readonly) BOOL active;
- (void)showPaths:(NSArray<NSString *> *)paths images:(LPImages *)images;
- (void)closeCompare;
- (void)adjustZoom:(NSString *)command;
@end

@interface LPHistogramView : NSView
- (void)updateWithBins:(NSData *)bins;
@end

@interface LPPane : NSView <NSTextFieldDelegate>
@property (weak) LPHost *owner;
@property LPCanvas *canvas;
@property LPGridView *grid;
@property LPCropView *cropOverlay;
@property LPCompareView *compareView;
@property NSView *bulkBar;
@property NSTextField *bulkLabel;
@property NSView *empty;
@property NSProgressIndicator *progress;
@property NSTextField *toast;
@property NSTextField *hud;
@property NSView *hudPill;
@property NSView *searchBar;
@property NSTextField *searchField;
@property NSTextField *searchCount;
@property NSButton *liveBadge;
@property NSButton *previous, *next;
@property NSTimer *hideToast, *hideArrows;
@property BOOL playing;
@property BOOL arrowsVisible;
@property BOOL gridVisible;
@property BOOL hudVisible;
@property BOOL searchVisible;
@property BOOL cropVisible;
@property BOOL compareVisible;
@property NSString *backgroundMode;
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
@end

@interface LPHost : NSObject <NSWindowDelegate, NSToolbarDelegate>
@property uint64_t handle;
@property NSWindow *window;
@property NSSplitViewController *split;
@property NSSplitViewItem *sidebar, *inspector;
@property NSTextView *info;
@property LPHistogramView *histogram;
@property LPSidebar *table;
@property LPPane *pane;
@property LPImages *images;
@property NSString *subtitle;
@property NSString *current;
@property NSMutableIndexSet *selectedIndices;
@property NSInteger selectionAnchor;
@property NSMutableArray<NSString *> *order;
@property NSMutableDictionary<NSString *, NSButton *> *buttons;
@property NSMutableDictionary<NSString *, NSToolbarItem *> *toolbarItems;
@property NSTimer *timer;
@property FSEventStreamRef watchStream;
@property id photoObserver;
@property BOOL sidebarWasCollapsedBeforeGrid;
@property BOOL openedSingleFile;
@property BOOL ownsHandle;
- (void)prepareWindow:(BOOL)buildMenus;
- (BOOL)dispatch:(NSString *)command value:(NSString *)value number:(int64_t)number;
- (BOOL)dispatchData:(NSString *)command data:(NSData *)data number:(int64_t)number;
- (void)openURLs:(NSArray<NSURL *> *)urls;
- (void)stopWatch;
- (void)send:(id)sender;
- (NSArray<NSString *> *)selectedPaths;
- (void)setSingleSelection:(NSUInteger)index;
- (void)modifySelectionAt:(NSUInteger)index modifiers:(NSEventModifierFlags)flags;
- (void)selectAllPhotos;
- (void)clearMultiSelection;
- (void)syncSelectionUI;
@end

@interface LPHost (Window)
- (void)buildWindow;
@end
@interface LPHost (Menus)
- (void)attachToolbar;
@end

@interface LPApp : NSObject <NSApplicationDelegate, NSMenuItemValidation, NSMenuDelegate>
@property NSMutableArray<LPHost *> *windows;
@property (weak) LPHost *active;
@property NSMutableDictionary<NSString *, NSMenu *> *menus;
@property NSMutableDictionary<NSString *, NSMenuItem *> *commands;
- (LPHost *)spawnWindowWithHandle:(uint64_t)handle ownsHandle:(BOOL)owns cascade:(BOOL)cascade;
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
void LPStripMetadataPaths(LPHost *target, NSArray<NSString *> *paths);
void LPSetWallpaper(LPHost *target, NSString *path);
void LPPresentConvertSheet(LPHost *target, NSArray<NSString *> *paths);
void LPPresentCompressSheet(LPHost *target, NSArray<NSString *> *paths);
BOOL LPCompressImageToTarget(NSString *srcPath, NSURL *dstURL, NSString *uti, uint64_t targetBytes, BOOL stripMeta, uint64_t *outFinalBytes);
BOOL LPCompressVideoToTarget(NSString *srcPath, NSURL *dstURL, uint64_t targetBytes, BOOL hevc, BOOL muteAudio, void (^progress)(double), uint64_t *outFinalBytes);
void LPPresentBatchRenameSheet(LPHost *target, NSArray<NSString *> *paths);
void LPTransferPathsToFolder(LPHost *target, NSArray<NSString *> *paths, BOOL move);
void LPPresentDefaultViewerPrompt(LPHost *target, BOOL automatic);
void LPUpdateToolbarForContext(LPHost *target);
void LPGrabVideoFrame(LPHost *target, NSString *path);
void LPPresentTrimVideoSheet(LPHost *target, NSString *path);
void LPRemuxToMP4(LPHost *target, NSString *path);
void LPPresentOpenURLSheet(LPHost *target);
