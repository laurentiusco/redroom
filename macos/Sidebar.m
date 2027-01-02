#import "Window.h"

LP_DIRECT_MEMBERS
@interface LPThumb : NSImageView
@property (nonatomic) NSString *path;
@property (nonatomic) id pendingToken;
@property (nonatomic, weak) LPHost *owner;
@property (nonatomic) NSTextField *badge;
@end
@implementation LPThumb
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layer.cornerRadius = 7;
        self.layer.borderColor = NSColor.controlAccentColor.CGColor;
        self.imageScaling = NSImageScaleProportionallyUpOrDown;
        NSTextField *badge = [NSTextField labelWithString:@""];
        badge.font = [NSFont monospacedDigitSystemFontOfSize:10 weight:NSFontWeightSemibold];
        badge.textColor = NSColor.whiteColor;
        badge.alignment = NSTextAlignmentCenter;
        badge.wantsLayer = YES;
        badge.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.72].CGColor;
        badge.layer.cornerRadius = 4;
        badge.hidden = YES;
        [self addSubview:badge];
        self.badge = badge;
        [self addTrackingArea:[[NSTrackingArea alloc] initWithRect:NSZeroRect
            options:NSTrackingMouseEnteredAndExited | NSTrackingActiveInKeyWindow | NSTrackingInVisibleRect
            owner:self userInfo:nil]];
    }
    return self;
}
- (void)layout {
    [super layout];
    if (!_badge.hidden) {
        NSSize s = _badge.fittingSize;
        CGFloat w = s.width + 8, h = s.height + 2;
        _badge.frame = NSMakeRect(self.bounds.size.width - w - 5, 5, w, h);
    }
}
- (void)mouseEntered:(NSEvent *)event { self.animator.alphaValue = 1; }
- (void)mouseExited:(NSEvent *)event { self.animator.alphaValue = self.layer.borderWidth > 0 ? 1 : 0.8; }
- (NSMenu *)menuForEvent:(NSEvent *)event {
    __block NSMenu *menu = nil;
    LPRunOnHost(_owner, ^BOOL { menu = LPContextMenu(self.path); return YES; });
    return menu;
}
@end

@implementation LPSidebar {
    uint32_t *_photoRows;
    NSUInteger _photoCount, _photoCap;
    CGFloat _thumbHeight;
    BOOL _hasGroups;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.rows = [NSMutableArray array];
        _thumbHeight = MAX(82, frame.size.width - 16);
        NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:@"thumbs"];
        column.resizingMask = NSTableColumnAutoresizingMask;
        column.width = frame.size.width;
        [self addTableColumn:column];
        self.headerView = nil;
        self.delegate = (id)self;
        self.dataSource = (id)self;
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

- (void)dealloc { free(_photoRows); }

- (NSUInteger)photoCount { return _photoCount; }

- (void)resetRows {
    [_rows removeAllObjects];
    _photoCount = 0;
    _hasGroups = NO;
}

- (void)addGroup:(NSString *)title count:(uint64_t)count {
    _hasGroups = YES;
    [_rows addObject:@{@"title": title, @"count": @(count)}];
}

- (void)addPhoto:(NSString *)path {
    if (_photoCount == _photoCap) {
        NSUInteger nextCap = _photoCap ? _photoCap * 2 : 64;
        _photoRows = realloc(_photoRows, nextCap * sizeof(uint32_t));
        _photoCap = nextCap;
    }
    _photoRows[_photoCount++] = (uint32_t)_rows.count;
    [_rows addObject:path];
}

- (NSInteger)rowForPhoto:(NSUInteger)index {
    return index < _photoCount ? (NSInteger)_photoRows[index] : NSNotFound;
}

- (NSString *)pathForPhoto:(NSUInteger)index {
    if (index >= _photoCount) return nil;
    NSUInteger row = _photoRows[index];
    return (row < _rows.count && [_rows[row] isKindOfClass:NSString.class]) ? _rows[row] : nil;
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)table { return _rows.count; }
- (BOOL)tableView:(NSTableView *)table isGroupRow:(NSInteger)row {
    return _hasGroups && ![_rows[row] isKindOfClass:NSString.class];
}
- (BOOL)tableView:(NSTableView *)table shouldSelectRow:(NSInteger)row { return ![self tableView:table isGroupRow:row]; }
- (CGFloat)tableView:(NSTableView *)table heightOfRow:(NSInteger)row {
    return (_hasGroups && ![_rows[row] isKindOfClass:NSString.class]) ? 25 : _thumbHeight;
}
- (void)setFrameSize:(NSSize)size {
    CGFloat old = self.frame.size.width;
    [super setFrameSize:size];
    if (old != size.width) {
        _thumbHeight = MAX(82, size.width - 16);
        if (_rows.count)
            [self noteHeightOfRowsWithIndexesChanged:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, _rows.count)]];
    }
}

- (NSView *)tableView:(NSTableView *)table viewForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
    if (_hasGroups && ![_rows[row] isKindOfClass:NSString.class]) {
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
    thumb.owner = _owner;
    if (thumb.pendingToken) {
        [_images cancelThumbnail:thumb.path token:thumb.pendingToken];
        thumb.pendingToken = nil;
    }
    BOOL selected = self.selectedRow == row;
    if (_owner.selectedIndices.count > 1) {
        NSUInteger lo = 0, hi = _photoCount;
        while (lo < hi) {
            NSUInteger mid = lo + (hi - lo) / 2;
            uint32_t v = _photoRows[mid];
            if (v < (uint32_t)row) lo = mid + 1;
            else if (v > (uint32_t)row) hi = mid;
            else { selected = [_owner.selectedIndices containsIndex:mid]; break; }
        }
    }
    thumb.layer.borderWidth = selected ? 2.5 : 0;
    thumb.alphaValue = selected ? 1 : 0.8;
    NSString *path = _rows[row];
    thumb.path = path;
    thumb.toolTip = LPIsPhotoURI(path) ? LPPhotoTitle(path, NO) : path.lastPathComponent;
    [thumb setAccessibilityLabel:thumb.toolTip];
    thumb.badge.hidden = YES;
    LPImage *cached = [_images cached:path full:NO];
    if (cached) {
        thumb.image = cached.image;
        if (cached.isVideo && cached.duration > 0) {
            thumb.badge.stringValue = LPFormatDuration(cached.duration);
            thumb.badge.hidden = NO;
            thumb.needsLayout = YES;
        }
        return thumb;
    }
    thumb.image = nil;
    __weak LPThumb *cell = thumb;
    thumb.pendingToken = [_images request:path full:NO priority:NSOperationQueuePriorityNormal completion:^(LPImage *result) {
        if ([cell.path isEqual:path]) {
            cell.pendingToken = nil;
            cell.image = result.image;
            if (result.isVideo && result.duration > 0) {
                cell.badge.stringValue = LPFormatDuration(result.duration);
                cell.badge.hidden = NO;
                cell.needsLayout = YES;
            }
        }
    }];
    return thumb;
}

- (void)clicked:(id)sender {
    NSInteger row = self.clickedRow;
    if (row < 0 || row >= (NSInteger)_rows.count || [self tableView:self isGroupRow:row]) return;
    NSUInteger lo = 0, hi = _photoCount;
    while (lo < hi) {
        NSUInteger mid = lo + (hi - lo) / 2;
        uint32_t v = _photoRows[mid];
        if (v < (uint32_t)row) lo = mid + 1;
        else if (v > (uint32_t)row) hi = mid;
        else {
            NSEventModifierFlags mods = NSApp.currentEvent.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagShift);
            [_owner modifySelectionAt:mid modifiers:mods];
            return;
        }
    }
}
- (void)selectPhoto:(NSUInteger)index {
    if (index >= _photoCount) return;
    NSInteger row = _photoRows[index];
    [self selectRowIndexes:[NSIndexSet indexSetWithIndex:row] byExtendingSelection:NO];
    [self scrollRowToVisible:row];
    [self syncSelection:_owner.selectedIndices.count > 1 ? _owner.selectedIndices : [NSIndexSet indexSetWithIndex:index]];
}
- (void)syncSelection:(NSIndexSet *)indices {
    NSMutableIndexSet *rows = [NSMutableIndexSet indexSet];
    [indices enumerateIndexesUsingBlock:^(NSUInteger idx, BOOL *stop) {
        if (idx < self->_photoCount) [rows addIndex:self->_photoRows[idx]];
    }];
    [self enumerateAvailableRowViewsUsingBlock:^(NSTableRowView *view, NSInteger visible) {
        NSView *cell = [view viewAtColumn:0];
        if ([cell isKindOfClass:LPThumb.class]) {
            BOOL sel = [rows containsIndex:(NSUInteger)visible];
            cell.layer.borderWidth = sel ? 2.5 : 0;
            cell.alphaValue = sel ? 1 : 0.8;
        }
    }];
}
- (id<NSPasteboardWriting>)tableView:(NSTableView *)table pasteboardWriterForRow:(NSInteger)row {
    if ([self tableView:self isGroupRow:row]) return nil;
    NSString *path = _rows[row];
    return LPIsPhotoURI(path) ? nil : [NSURL fileURLWithPath:path];
}
- (NSMenu *)menuForEvent:(NSEvent *)event {
    NSPoint pt = [self convertPoint:event.locationInWindow fromView:nil];
    NSInteger row = [self rowAtPoint:pt];
    if (row >= 0 && row < (NSInteger)_rows.count && [self tableView:self isGroupRow:row]) {
        NSDictionary *group = _rows[row];
        NSMutableArray<NSString *> *groupPaths = [NSMutableArray array];
        for (NSInteger r = row + 1; r < (NSInteger)_rows.count; r++) {
            if (![_rows[r] isKindOfClass:NSString.class]) break;
            [groupPaths addObject:_rows[r]];
        }
        return LPFolderContextMenu(groupPaths, group[@"title"]);
    }
    return [super menuForEvent:event];
}
@end

void redroom_begin_rows(void) { [host.table resetRows]; }
void redroom_group(TEXT(title), uint64_t count) { [host.table addGroup:STRING(title) count:count]; }
void redroom_photo(TEXT(path)) { [host.table addPhoto:STRING(path)]; }
void redroom_end_rows(TEXT(footer)) {
    NSString *text = STRING(footer);
    if (LPIsPhotoURI(text)) {
        NSRange sep = [text rangeOfString:@"  ·  "];
        if (sep.location != NSNotFound) {
            NSString *root = [text substringToIndex:sep.location];
            text = [LPPhotoSourceTitle(root) stringByAppendingString:[text substringFromIndex:sep.location]];
        }
    }
    host.table.footer.stringValue = text;
    [host.selectedIndices removeAllIndexes];
    host.selectionAnchor = -1;
    [host.pane updateBulkBar:nil];
    [host.table reloadData];
    [host.pane.grid reloadFromRows:host.table.rows photoCount:host.table.photoCount];
}
void redroom_select(uint64_t index, TEXT(title), TEXT(subtitle)) {
    NSString *raw = STRING(title);
    BOOL isLive = LPIsPhotoURI(raw) && LPPhotoIsLive(raw);
    host.window.title = LPIsPhotoURI(raw) ? LPPhotoTitle(raw, YES) : raw;
    NSString *selPath = (index < host.table.photoCount) ? [host.table pathForPhoto:(NSUInteger)index] : nil;
    host.window.representedURL = LPCanReadDiskFile(selPath) ? [NSURL fileURLWithPath:selPath] : nil;
    host.subtitle = STRING(subtitle);
    host.window.subtitle = host.subtitle;
    if (host.selectedIndices.count <= 1 && index < host.table.photoCount) {
        [host.selectedIndices removeAllIndexes];
        [host.selectedIndices addIndex:(NSUInteger)index];
        host.selectionAnchor = (NSInteger)index;
    }
    [host.table selectPhoto:index];
    [host.pane.grid selectPhoto:index];
    [host.pane updateArrows:index count:host.table.photoCount];
    [host.pane updateLiveBadge:isLive];
}

void redroom_scroll(uint64_t index, uint64_t ahead) {
    LPSidebar *table = host.table;
    NSInteger curRow = [table rowForPhoto:index], aheadRow = [table rowForPhoto:ahead];
    if (curRow == NSNotFound || aheadRow == NSNotFound) return;
    NSRect current = [table rectOfRow:curRow];
    NSRect target = [table rectOfRow:aheadRow];
    NSRect both = NSUnionRect(current, target);
    if (both.size.height <= table.visibleRect.size.height) [table scrollRectToVisible:both];
}
