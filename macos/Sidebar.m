#import "Window.h"

@interface LPThumb : NSImageView
@property NSString *path;
@end
@implementation LPThumb
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
            options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
            owner:self userInfo:nil]];
    }
    return self;
}
- (void)mouseEntered:(NSEvent *)event { self.animator.alphaValue = 1; }
- (void)mouseExited:(NSEvent *)event { self.animator.alphaValue = self.layer.borderWidth > 0 ? 1 : 0.8; }
- (NSMenu *)menuForEvent:(NSEvent *)event { return LPContextMenu(self.path); }
@end

@implementation LPSidebar
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.rows = [NSMutableArray array];
        self.indices = [NSMutableArray array];
        NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:@"thumbs"];
        column.resizingMask = NSTableColumnAutoresizingMask;
        column.width = frame.size.width;
        [self addTableColumn:column];
        self.headerView = nil;
        self.delegate = self;
        self.dataSource = self;
        self.style = NSTableViewStylePlain;
        self.intercellSpacing = NSMakeSize(0, 5);
        self.floatsGroupRows = YES;
        self.selectionHighlightStyle = NSTableViewSelectionHighlightStyleNone;
        self.backgroundColor = NSColor.clearColor;
        self.target = self;
        self.action = @selector(clicked:);
        [self setDraggingSourceOperationMask:NSDragOperationCopy forLocal:NO];
    }
    return self;
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)table { return _rows.count; }
- (BOOL)tableView:(NSTableView *)table isGroupRow:(NSInteger)row { return [_rows[row] isKindOfClass:NSDictionary.class]; }
- (BOOL)tableView:(NSTableView *)table shouldSelectRow:(NSInteger)row { return ![self tableView:table isGroupRow:row]; }
- (CGFloat)tableView:(NSTableView *)table heightOfRow:(NSInteger)row {
    return [self tableView:table isGroupRow:row] ? 25 : MAX(82, self.bounds.size.width - 16);
}
- (void)setFrameSize:(NSSize)size {
    CGFloat old = self.frame.size.width;
    [super setFrameSize:size];
    if (old != size.width && _rows.count)
        [self noteHeightOfRowsWithIndexesChanged:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, _rows.count)]];
}

- (NSView *)tableView:(NSTableView *)table viewForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    if ([self tableView:self isGroupRow:row]) {
        NSDictionary *group = _rows[row];
        NSTextField *label = [self makeViewWithIdentifier:@"header" owner:self] ?: [NSTextField labelWithString:@""];
        label.identifier = @"header";
        label.stringValue = [NSString stringWithFormat:@"  %@   ·  %@", group[@"title"], group[@"count"]];
        label.toolTip = group[@"title"];
        label.font = [NSFont systemFontOfSize:11 weight:NSFontWeightSemibold];
        label.lineBreakMode = NSLineBreakByTruncatingHead;
        return label;
    }
    LPThumb *thumb = [self makeViewWithIdentifier:@"photo" owner:self] ?: [LPThumb new];
    thumb.identifier = @"photo";
    thumb.wantsLayer = YES;
    thumb.layer.cornerRadius = 7;
    thumb.layer.borderColor = NSColor.controlAccentColor.CGColor;
    thumb.layer.borderWidth = self.selectedRow == row ? 2.5 : 0;
    thumb.alphaValue = self.selectedRow == row ? 1 : 0.8;
    thumb.imageScaling = NSImageScaleProportionallyUpOrDown;
    NSString *path = _rows[row];
    thumb.path = path;
    thumb.toolTip = path.lastPathComponent;
    [thumb setAccessibilityLabel:path.lastPathComponent];
    thumb.image = nil;
    __weak LPThumb *cell = thumb;
    [_images request:path full:NO priority:NSOperationQueuePriorityNormal completion:^(LPImage *result) {
        if ([cell.path isEqual:path]) cell.image = result.image;
    }];
    return thumb;
}

- (void)clicked:(id)sender {
    NSInteger row = self.clickedRow;
    if (row < 0 || row >= (NSInteger)_rows.count || [self tableView:self isGroupRow:row]) return;
    NSUInteger index = [_indices indexOfObject:@(row)];
    if (index != NSNotFound) LPEvent(@"select", @"", index);
}
- (void)selectPhoto:(NSUInteger)index {
    if (index >= _indices.count) return;
    NSInteger row = _indices[index].integerValue;
    [self selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
    [self scrollRowToVisible:row];
    [self enumerateAvailableRowViewsUsingBlock:^(NSTableRowView *view, NSInteger visible) {
        NSView *cell = [view viewAtColumn:0];
        if ([cell isKindOfClass:LPThumb.class]) {
            cell.layer.borderWidth = visible == row ? 2.5 : 0;
            cell.alphaValue = visible == row ? 1 : 0.8;
        }
    }];
}
- (id<NSPasteboardWriting>)tableView:(NSTableView *)table pasteboardWriterForRow:(NSInteger)row {
    return [self tableView:self isGroupRow:row] ? nil : [NSURL fileURLWithPath:_rows[row]];
}
@end

void loupe_begin_rows(void) {
    [host.table.rows removeAllObjects];
    [host.table.indices removeAllObjects];
}
void loupe_group(TEXT(title), uint64_t count) {
    [host.table.rows addObject:@{@"title": STRING(title), @"count": @(count)}];
}
void loupe_photo(TEXT(path)) {
    [host.table.indices addObject:@(host.table.rows.count)];
    [host.table.rows addObject:STRING(path)];
}
void loupe_end_rows(TEXT(footer)) {
    host.table.footer.stringValue = STRING(footer);
    [host.table reloadData];
}
void loupe_select(uint64_t index, TEXT(title), TEXT(subtitle)) {
    host.window.title = STRING(title);
    host.subtitle = STRING(subtitle);
    host.window.subtitle = host.subtitle;
    [host.table selectPhoto:index];
    [host.pane updateArrows:index count:host.table.indices.count];
}

void loupe_scroll(uint64_t index, uint64_t ahead) {
    LPSidebar *table = host.table;
    if (index >= table.indices.count || ahead >= table.indices.count) return;
    NSRect current = [table rectOfRow:table.indices[index].integerValue];
    NSRect target = [table rectOfRow:table.indices[ahead].integerValue];
    NSRect both = NSUnionRect(current, target);
    if (both.size.height <= table.visibleRect.size.height) [table scrollRectToVisible:both];
}
