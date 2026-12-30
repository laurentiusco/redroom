#import "Host.h"

@interface LPSidebar : NSTableView <NSTableViewDelegate, NSTableViewDataSource>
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

@interface LPPane : NSView
@property LPCanvas *canvas;
@property NSView *empty;
@property NSProgressIndicator *progress;
@property NSTextField *toast;
@property NSButton *previous, *next;
@property NSTimer *hideToast, *hideArrows;
@property BOOL playing;
@property BOOL arrowsVisible;
- (void)updateArrows:(NSInteger)index count:(NSInteger)count;
@end

@interface LPHost : NSObject <NSApplicationDelegate, NSMenuItemValidation, NSWindowDelegate>
@property uint64_t handle;
@property NSWindow *window;
@property NSSplitViewController *split;
@property NSSplitViewItem *sidebar, *inspector;
@property NSTextView *info;
@property LPSidebar *table;
@property LPPane *pane;
@property LPImages *images;
@property NSString *subtitle;
@property NSString *current;
@property NSMutableDictionary<NSString *, NSMenu *> *menus;
@property NSMutableDictionary<NSString *, NSMenuItem *> *commands;
@property NSMutableArray<NSString *> *order;
@property NSMutableDictionary<NSString *, NSButton *> *buttons;
@property NSTimer *timer;
- (void)prepareWindow;
- (void)send:(id)sender;
@end
@interface LPHost (Window)
- (void)buildWindow;
@end
@interface LPHost (Menus) <NSToolbarDelegate, NSMenuDelegate>
- (void)attachToolbar;
@end

extern LPHost *host;
NSImage *LPSymbol(NSString *symbol);
