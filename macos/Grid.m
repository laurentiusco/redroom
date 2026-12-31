#import "Window.h"

LP_DIRECT_MEMBERS
@interface LPGridCell : NSCollectionViewItem
@property (nonatomic) NSString *path;
@property (nonatomic) id pendingToken;
@property (nonatomic, weak) LPImages *images;
@property (nonatomic, weak) LPHost *owner;
@property (nonatomic) NSInteger photoIndex;
@property (nonatomic) NSTextField *badge;
- (void)applySelected:(BOOL)sel;
@end

LP_DIRECT_MEMBERS
@interface LPGridTileView : NSView
@property (nonatomic, weak) LPGridCell *item;
@end

@implementation LPGridTileView
- (void)mouseDown:(NSEvent *)event {
    [super mouseDown:event];
    LPGridCell *it = _item;
    if (!it || !it.owner) return;
    NSEventModifierFlags mods = event.modifierFlags & (NSEventModifierFlagCommand | NSEventModifierFlagShift);
    if (mods) {
        [it.owner modifySelectionAt:(NSUInteger)it.photoIndex modifiers:mods];
        return;
    }
    [it.owner setSingleSelection:(NSUInteger)it.photoIndex];
    [it.owner dispatch:@"select" value:@"" number:it.photoIndex];
    if (event.clickCount == 2) [it.owner dispatch:@"openSelected" value:@"" number:0];
}
- (NSMenu *)menuForEvent:(NSEvent *)event {
    LPGridCell *it = _item;
    if (!it || !it.owner) return nil;
    __block NSMenu *menu = nil;
    LPRunOnHost(it.owner, ^BOOL { menu = LPContextMenu(it.path); return YES; });
    return menu;
}
@end

@implementation LPGridCell
- (void)loadView {
    LPGridTileView *v = [[LPGridTileView alloc] initWithFrame:NSMakeRect(0, 0, 160, 160)];
    v.item = self;
    v.wantsLayer = YES;
    v.layer.cornerRadius = 8;
    v.layer.masksToBounds = YES;
    v.layer.backgroundColor = [NSColor colorWithWhite:1 alpha:0.04].CGColor;
    v.layer.borderColor = [NSColor colorWithWhite:1 alpha:0.08].CGColor;
    v.layer.borderWidth = 1;

    NSImageView *iv = [[NSImageView alloc] initWithFrame:v.bounds];
    iv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    iv.imageScaling = NSImageScaleProportionallyUpOrDown;
    [v addSubview:iv];
    self.imageView = iv;

    NSTextField *badge = [NSTextField labelWithString:@""];
    badge.font = [NSFont monospacedDigitSystemFontOfSize:10.5 weight:NSFontWeightSemibold];
    badge.textColor = NSColor.whiteColor;
    badge.alignment = NSTextAlignmentCenter;
    badge.wantsLayer = YES;
    badge.layer.backgroundColor = [NSColor colorWithWhite:0 alpha:0.72].CGColor;
    badge.layer.cornerRadius = 4;
    badge.hidden = YES;
    [v addSubview:badge];
    self.badge = badge;
    self.view = v;
}

- (void)viewDidLayout {
    [super viewDidLayout];
    if (!_badge.hidden) {
        NSSize s = _badge.fittingSize;
        CGFloat w = s.width + 10, h = s.height + 3;
        _badge.frame = NSMakeRect(self.view.bounds.size.width - w - 6, 6, w, h);
    }
}

- (void)prepareForReuse {
    [super prepareForReuse];
    if (_pendingToken) {
        [_images cancelThumbnail:_path token:_pendingToken];
        _pendingToken = nil;
    }
    _path = nil;
    self.imageView.image = nil;
    _badge.hidden = YES;
    [self applySelected:NO];
}

- (void)applySelected:(BOOL)sel {
    self.view.layer.borderColor = sel ? NSColor.controlAccentColor.CGColor : [NSColor colorWithWhite:1 alpha:0.08].CGColor;
    self.view.layer.borderWidth = sel ? 2.5 : 1;
}
@end

LP_DIRECT_MEMBERS
@interface LPGridHeader : NSView
@property (nonatomic) NSTextField *label;
@property (nonatomic) NSArray<NSString *> *sectionPaths;
@property (nonatomic) NSString *sectionTitle;
@end
@implementation LPGridHeader
- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.wantsLayer = YES;
        self.layer.backgroundColor = [NSColor colorWithWhite:0.09 alpha:0.92].CGColor;
        _label = [NSTextField labelWithString:@""];
        _label.font = [NSFont systemFontOfSize:12 weight:NSFontWeightSemibold];
        _label.textColor = NSColor.secondaryLabelColor;
        _label.lineBreakMode = NSLineBreakByTruncatingTail;
        [self addSubview:_label];
    }
    return self;
}
- (void)layout {
    [super layout];
    _label.frame = NSMakeRect(16, floor((self.bounds.size.height - 16) / 2), MAX(0, self.bounds.size.width - 32), 16);
}
- (NSMenu *)menuForEvent:(NSEvent *)event {
    return LPFolderContextMenu(_sectionPaths, _sectionTitle);
}
@end

LP_DIRECT_MEMBERS
@interface LPGridSection : NSObject
@property (nonatomic) NSString *title;
@property (nonatomic) NSUInteger startIndex;
@property (nonatomic) NSMutableArray<NSString *> *paths;
@end
@implementation LPGridSection
@end

LP_DIRECT_MEMBERS
@interface LPGridView ()
- (NSIndexPath *)indexPathForPhoto:(NSUInteger)index;
@end

@implementation LPGridView {
    NSCollectionView *_collection;
    NSCollectionViewFlowLayout *_layout;
    NSMutableArray<LPGridSection *> *_sections;
    NSUInteger _photoCount;
}

- (instancetype)initWithFrame:(NSRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.drawsBackground = NO;
        self.hasVerticalScroller = YES;
        self.autohidesScrollers = YES;
        _itemSize = 168;
        _selectedIndex = -1;
        _sections = [NSMutableArray array];

        _layout = [NSCollectionViewFlowLayout new];
        _layout.itemSize = NSMakeSize(_itemSize, _itemSize);
        _layout.minimumInteritemSpacing = 10;
        _layout.minimumLineSpacing = 10;
        _layout.sectionInset = NSEdgeInsetsMake(12, 16, 16, 16);
        _layout.sectionHeadersPinToVisibleBounds = YES;

        _collection = [[NSCollectionView alloc] initWithFrame:self.bounds];
        _collection.collectionViewLayout = _layout;
        _collection.dataSource = (id)self;
        _collection.delegate = (id)self;
        _collection.selectable = NO;
        _collection.backgroundColors = @[NSColor.clearColor];
        [_collection registerClass:LPGridCell.class forItemWithIdentifier:@"tile"];
        [_collection registerClass:LPGridHeader.class forSupplementaryViewOfKind:NSCollectionElementKindSectionHeader
                    withIdentifier:@"header"];
        self.documentView = _collection;
    }
    return self;
}

- (void)reloadFromRows:(NSArray *)rows photoCount:(NSUInteger)count {
    [_sections removeAllObjects];
    _photoCount = count;
    LPGridSection *current = nil;
    NSUInteger idx = 0;
    for (id row in rows) {
        if ([row isKindOfClass:NSDictionary.class]) {
            current = [LPGridSection new];
            current.title = [NSString stringWithFormat:@"%@  ·  %@", row[@"title"], row[@"count"]];
            current.startIndex = idx;
            current.paths = [NSMutableArray array];
            [_sections addObject:current];
        } else if ([row isKindOfClass:NSString.class]) {
            if (!current) {
                current = [LPGridSection new];
                current.title = @"";
                current.startIndex = 0;
                current.paths = [NSMutableArray array];
                [_sections addObject:current];
            }
            [current.paths addObject:row];
            idx++;
        }
    }
    [_collection reloadData];
}

- (void)reloadPhoto:(NSString *)path {
    if (!path.length) return;
    for (NSUInteger s = 0; s < _sections.count; s++) {
        NSUInteger idx = [_sections[s].paths indexOfObject:path];
        if (idx != NSNotFound) {
            NSIndexPath *ip = [NSIndexPath indexPathForItem:(NSInteger)idx inSection:(NSInteger)s];
            [_collection reloadItemsAtIndexPaths:[NSSet setWithObject:ip]];
            return;
        }
    }
}

- (NSIndexPath *)indexPathForPhoto:(NSUInteger)index {
    for (NSUInteger s = 0; s < _sections.count; s++) {
        LPGridSection *sec = _sections[s];
        if (index >= sec.startIndex && index < sec.startIndex + sec.paths.count)
            return [NSIndexPath indexPathForItem:(NSInteger)(index - sec.startIndex) inSection:(NSInteger)s];
    }
    return nil;
}

- (void)selectPhoto:(NSUInteger)index {
    NSInteger old = _selectedIndex;
    _selectedIndex = (index < _photoCount) ? (NSInteger)index : -1;
    if (_owner.selectedIndices.count > 1) {
        [self syncSelection:_owner.selectedIndices];
    } else {
        if (old >= 0) {
            NSIndexPath *oldIP = [self indexPathForPhoto:(NSUInteger)old];
            if (oldIP) [(LPGridCell *)[_collection itemAtIndexPath:oldIP] applySelected:NO];
        }
        if (_selectedIndex >= 0) {
            NSIndexPath *ip = [self indexPathForPhoto:(NSUInteger)_selectedIndex];
            if (ip) {
                [(LPGridCell *)[_collection itemAtIndexPath:ip] applySelected:YES];
                if (!self.hidden) {
                    [_collection scrollToItemsAtIndexPaths:[NSSet setWithObject:ip]
                                            scrollPosition:NSCollectionViewScrollPositionNearestHorizontalEdge];
                }
            }
        }
    }
}

- (void)syncSelection:(NSIndexSet *)indices {
    for (NSCollectionViewItem *item in _collection.visibleItems) {
        if ([item isKindOfClass:LPGridCell.class]) {
            LPGridCell *cell = (LPGridCell *)item;
            BOOL sel = indices.count > 0 ? [indices containsIndex:(NSUInteger)cell.photoIndex]
                                         : (cell.photoIndex == _selectedIndex);
            [cell applySelected:sel];
        }
    }
}

- (void)scaleTiles:(CGFloat)factor {
    CGFloat next = MAX(104, MIN(288, round(_itemSize * factor)));
    if (next == _itemSize) return;
    _itemSize = next;
    _layout.itemSize = NSMakeSize(_itemSize, _itemSize);
    [_layout invalidateLayout];
}

- (BOOL)handleKeyCode:(unsigned short)keyCode {
    if (_photoCount == 0) return NO;
    CGFloat avail = MAX(_itemSize, self.contentSize.width - 32);
    NSInteger cols = MAX(1, (NSInteger)floor((avail + 10) / (_itemSize + 10)));
    NSInteger cur = _selectedIndex >= 0 ? _selectedIndex : 0;
    NSInteger target = cur;
    if (keyCode == 123) target = cur - 1;
    else if (keyCode == 124) target = cur + 1;
    else if (keyCode == 126) target = cur - cols;
    else if (keyCode == 125) target = cur + cols;
    else return NO;
    target = MAX(0, MIN((NSInteger)_photoCount - 1, target));
    if (target != cur) [_owner dispatch:@"select" value:@"" number:target];
    return YES;
}

- (NSInteger)numberOfSectionsInCollectionView:(NSCollectionView *)cv { return (NSInteger)_sections.count; }
- (NSInteger)collectionView:(NSCollectionView *)cv numberOfItemsInSection:(NSInteger)section {
    return (NSInteger)_sections[(NSUInteger)section].paths.count;
}

- (NSSize)collectionView:(NSCollectionView *)cv layout:(NSCollectionViewLayout *)layout
referenceSizeForHeaderInSection:(NSInteger)section {
    return _sections[(NSUInteger)section].title.length ? NSMakeSize(cv.bounds.size.width, 30) : NSZeroSize;
}

- (NSView *)collectionView:(NSCollectionView *)cv viewForSupplementaryElementOfKind:(NSCollectionViewSupplementaryElementKind)kind
               atIndexPath:(NSIndexPath *)indexPath {
    LPGridHeader *hdr = [cv makeSupplementaryViewOfKind:kind withIdentifier:@"header" forIndexPath:indexPath];
    LPGridSection *sec = _sections[(NSUInteger)indexPath.section];
    hdr.label.stringValue = sec.title;
    hdr.sectionTitle = sec.title;
    hdr.sectionPaths = sec.paths;
    return hdr;
}

- (NSCollectionViewItem *)collectionView:(NSCollectionView *)cv itemForRepresentedObjectAtIndexPath:(NSIndexPath *)indexPath {
    LPGridCell *cell = [cv makeItemWithIdentifier:@"tile" forIndexPath:indexPath];
    LPGridSection *sec = _sections[(NSUInteger)indexPath.section];
    NSString *path = sec.paths[(NSUInteger)indexPath.item];
    NSUInteger flatIdx = sec.startIndex + (NSUInteger)indexPath.item;
    cell.owner = _owner;
    cell.images = _images;
    cell.path = path;
    cell.photoIndex = (NSInteger)flatIdx;
    cell.view.toolTip = LPIsPhotoURI(path) ? LPPhotoTitle(path, NO) : path.lastPathComponent;
    BOOL sel = _owner.selectedIndices.count > 1 ? [_owner.selectedIndices containsIndex:flatIdx]
                                                : ((NSInteger)flatIdx == _selectedIndex);
    [cell applySelected:sel];

    void (^applyResult)(LPImage *) = ^(LPImage *res) {
        if (!res) return;
        cell.imageView.image = res.image;
        if (res.isVideo && res.duration > 0) {
            cell.badge.stringValue = LPFormatDuration(res.duration);
            cell.badge.hidden = NO;
            cell.view.needsLayout = YES;
        }
    };
    LPImage *cached = [_images cached:path full:NO];
    if (cached) {
        applyResult(cached);
        return cell;
    }
    __weak LPGridCell *weakCell = cell;
    cell.pendingToken = [_images request:path full:NO priority:NSOperationQueuePriorityNormal completion:^(LPImage *res) {
        if ([weakCell.path isEqual:path]) {
            weakCell.pendingToken = nil;
            if (res) {
                weakCell.imageView.image = res.image;
                if (res.isVideo && res.duration > 0) {
                    weakCell.badge.stringValue = LPFormatDuration(res.duration);
                    weakCell.badge.hidden = NO;
                    weakCell.view.needsLayout = YES;
                }
            }
        }
    }];
    return cell;
}
@end
