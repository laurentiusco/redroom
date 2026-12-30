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
- (void)selectPhoto:(NSUInteger)index;
@end

@interface LPGridView : NSScrollView <NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout>
@property (weak) LPHost *owner;
@property LPImages *images;
@property CGFloat itemSize;
@property NSInteger selectedIndex;
- (void)reloadFromRows:(NSArray *)rows photoCount:(NSUInteger)count;
- (void)selectPhoto:(NSUInteger)index;
- (BOOL)handleKeyCode:(unsigned short)keyCode;
- (void)scaleTiles:(CGFloat)factor;
@end

@interface LPHistogramView : NSView
- (void)updateWithBins:(NSData *)bins;
@end

@interface LPPane : NSView <NSTextFieldDelegate>
@property (weak) LPHost *owner;
@property LPCanvas *canvas;
@property LPGridView *grid;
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
@property NSString *backgroundMode;
- (void)updateArrows:(NSInteger)index count:(NSInteger)count;
- (void)setGridMode:(BOOL)enabled;
- (void)setSearchMode:(BOOL)visible;
- (void)setHudText:(NSString *)text;
- (void)applyBackground:(NSString *)mode;
- (void)updateLiveBadge:(BOOL)isLive;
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
@property NSMutableArray<NSString *> *order;
@property NSMutableDictionary<NSString *, NSButton *> *buttons;
@property NSTimer *timer;
@property FSEventStreamRef watchStream;
@property id photoObserver;
@property BOOL sidebarWasCollapsedBeforeGrid;
@property BOOL ownsHandle;
- (void)prepareWindow:(BOOL)buildMenus;
- (BOOL)dispatch:(NSString *)command value:(NSString *)value number:(int64_t)number;
- (BOOL)dispatchData:(NSString *)command data:(NSData *)data number:(int64_t)number;
- (void)openURLs:(NSArray<NSURL *> *)urls;
- (void)stopWatch;
- (void)send:(id)sender;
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
