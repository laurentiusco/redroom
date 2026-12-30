#import "Host.h"

@interface LPSidebar : NSTableView <NSTableViewDelegate, NSTableViewDataSource>
@property NSTextField *footer;
@property NSMutableArray<NSNumber *> *indices;
@property LPImages *images;
@property NSMutableArray *rows;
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
@interface LPHost (Menus) <NSToolbarDelegate>
- (void)attachToolbar;
@end

extern LPHost *host;
static inline NSImage *Symbol(NSString *symbol) {
    return [NSImage imageWithSystemSymbolName:symbol accessibilityDescription:nil];
}
