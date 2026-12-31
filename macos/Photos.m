#import "Window.h"
#import <Photos/Photos.h>
#import <CoreLocation/CoreLocation.h>
#import <os/lock.h>
#import <time.h>

static os_unfair_lock photoLock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSString *, PHAsset *> *assetCache;
static NSMutableDictionary<NSString *, NSString *> *titleCache;
static NSMutableDictionary<NSString *, NSString *> *albumNames;

static void EnsureCaches(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        assetCache = [NSMutableDictionary dictionary];
        titleCache = [NSMutableDictionary dictionary];
        albumNames = [NSMutableDictionary dictionary];
    });
}

BOOL LPIsPhotoURI(NSString *path) { return [path hasPrefix:@"ph://"]; }

static NSString *EncodeID(NSString *raw) {
    return [raw stringByReplacingOccurrencesOfString:@"/" withString:@"~"];
}

static NSString *DecodeID(NSString *encoded) {
    return [encoded stringByReplacingOccurrencesOfString:@"~" withString:@"/"];
}

static BOOL IsAuthorized(void) {
    PHAuthorizationStatus st = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
    return st == PHAuthorizationStatusAuthorized || st == PHAuthorizationStatusLimited;
}

static PHAsset *AssetForURI(NSString *uri) {
    if (!LPIsPhotoURI(uri)) return nil;
    NSString *key = uri.lastPathComponent;
    if (!key.length) return nil;
    EnsureCaches();
    os_unfair_lock_lock(&photoLock);
    PHAsset *asset = assetCache[key];
    os_unfair_lock_unlock(&photoLock);
    if (asset) return asset;
    if (!IsAuthorized()) return nil;
    PHFetchResult<PHAsset *> *res = [PHAsset fetchAssetsWithLocalIdentifiers:@[DecodeID(key)] options:nil];
    asset = res.firstObject;
    if (asset) {
        os_unfair_lock_lock(&photoLock);
        assetCache[key] = asset;
        os_unfair_lock_unlock(&photoLock);
    }
    return asset;
}

BOOL LPPhotoIsVideo(NSString *uri) {
    PHAsset *asset = AssetForURI(uri);
    return asset && asset.mediaType == PHAssetMediaTypeVideo;
}

BOOL LPPhotoIsLive(NSString *uri) {
    PHAsset *asset = AssetForURI(uri);
    return asset && (asset.mediaSubtypes & PHAssetMediaSubtypePhotoLive) != 0;
}

BOOL LPPhotoIsFavorite(NSString *uri) {
    PHAsset *asset = AssetForURI(uri);
    return asset ? asset.isFavorite : NO;
}

BOOL LPPhotoCanFavorite(NSString *uri) {
    PHAsset *asset = AssetForURI(uri);
    return asset && [asset canPerformEditOperation:PHAssetEditOperationProperties];
}

BOOL LPPhotoCanDelete(NSString *uri) {
    PHAsset *asset = AssetForURI(uri);
    return asset && [asset canPerformEditOperation:PHAssetEditOperationDelete];
}

int64_t LPPhotoKind(NSString *path) {
    if (!LPIsPhotoURI(path) || !IsAuthorized()) return 0;
    if ([path isEqual:@"ph://all"] || [path isEqual:@"ph://favorites"] ||
        [path isEqual:@"ph://screenshots"] || [path hasPrefix:@"ph://album/"])
        return 2;
    return AssetForURI(path) ? 1 : 0;
}

NSString *LPPhotoSourceTitle(NSString *root) {
    if ([root isEqual:@"ph://all"]) return @"Photos Library";
    if ([root isEqual:@"ph://favorites"]) return @"Favorites";
    if ([root isEqual:@"ph://screenshots"]) return @"Screenshots";
    if ([root hasPrefix:@"ph://album/"]) {
        NSString *key = [root substringFromIndex:11];
        EnsureCaches();
        os_unfair_lock_lock(&photoLock);
        NSString *name = albumNames[key];
        os_unfair_lock_unlock(&photoLock);
        if (name.length) return name;
        if (IsAuthorized()) {
            PHAssetCollection *col = [PHAssetCollection fetchAssetCollectionsWithLocalIdentifiers:@[DecodeID(key)] options:nil].firstObject;
            if (col.localizedTitle.length) {
                os_unfair_lock_lock(&photoLock);
                albumNames[key] = col.localizedTitle;
                os_unfair_lock_unlock(&photoLock);
                return col.localizedTitle;
            }
        }
        return @"Album";
    }
    return root.lastPathComponent;
}

NSString *LPPhotoTitle(NSString *uri, BOOL fetchFilename) {
    if (!LPIsPhotoURI(uri)) return uri.lastPathComponent;
    NSString *key = uri.lastPathComponent;
    EnsureCaches();
    os_unfair_lock_lock(&photoLock);
    NSString *cached = titleCache[key];
    os_unfair_lock_unlock(&photoLock);
    if (cached.length) return cached;
    PHAsset *asset = AssetForURI(uri);
    if (!asset) return @"Photo";
    if (fetchFilename) {
        NSString *name = nil;
        for (PHAssetResource *r in [PHAssetResource assetResourcesForAsset:asset]) {
            if (r.type == PHAssetResourceTypePhoto || r.type == PHAssetResourceTypeFullSizePhoto ||
                r.type == PHAssetResourceTypeVideo || r.type == PHAssetResourceTypeFullSizeVideo) {
                name = r.originalFilename;
                if (name.length) break;
            }
        }
        if (!name.length) name = [PHAssetResource assetResourcesForAsset:asset].firstObject.originalFilename;
        if (name.length) {
            os_unfair_lock_lock(&photoLock);
            titleCache[key] = name;
            os_unfair_lock_unlock(&photoLock);
            return name;
        }
    }
    if (asset.creationDate) {
        return [NSDateFormatter localizedStringFromDate:asset.creationDate
                                              dateStyle:NSDateFormatterMediumStyle
                                              timeStyle:NSDateFormatterShortStyle];
    }
    return @"Photo";
}

static void RunScan(LPHost *target, NSString *source, uint64_t limit, int64_t generation, bool (^isCurrent)(void)) {
    EnsureCaches();
    PHFetchOptions *opts = [PHFetchOptions new];
    opts.predicate = [NSPredicate predicateWithFormat:@"mediaType == %d OR mediaType == %d",
                      PHAssetMediaTypeImage, PHAssetMediaTypeVideo];
    opts.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    if (limit > 0) opts.fetchLimit = (NSUInteger)limit;

    PHFetchResult<PHAsset *> *assets = nil;
    BOOL groupByMonth = YES;
    if ([source isEqual:@"ph://all"]) {
        assets = [PHAsset fetchAssetsWithOptions:opts];
    } else if ([source isEqual:@"ph://favorites"]) {
        PHAssetCollection *col = [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeSmartAlbum
                                                                          subtype:PHAssetCollectionSubtypeSmartAlbumFavorites
                                                                          options:nil].firstObject;
        if (col) assets = [PHAsset fetchAssetsInAssetCollection:col options:opts];
    } else if ([source isEqual:@"ph://screenshots"]) {
        PHAssetCollection *col = [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeSmartAlbum
                                                                          subtype:PHAssetCollectionSubtypeSmartAlbumScreenshots
                                                                          options:nil].firstObject;
        if (col) assets = [PHAsset fetchAssetsInAssetCollection:col options:opts];
    } else if ([source hasPrefix:@"ph://album/"]) {
        groupByMonth = NO;
        NSString *key = [source substringFromIndex:11];
        PHAssetCollection *col = [PHAssetCollection fetchAssetCollectionsWithLocalIdentifiers:@[DecodeID(key)] options:nil].firstObject;
        if (col) {
            if (col.localizedTitle.length) {
                os_unfair_lock_lock(&photoLock);
                albumNames[key] = col.localizedTitle;
                os_unfair_lock_unlock(&photoLock);
            }
            assets = [PHAsset fetchAssetsInAssetCollection:col options:opts];
        }
    }

    NSMutableData *buf = [NSMutableData dataWithCapacity:MAX((NSUInteger)4096, assets.count * 72)];
    uint32_t count = 0;
    [buf appendBytes:&count length:sizeof(count)];
    NSMutableDictionary<NSString *, PHAsset *> *nextCache = [NSMutableDictionary dictionaryWithCapacity:assets.count];

    const char *srcUtf8 = source.UTF8String ?: "ph://all";
    size_t srcLen = strlen(srcUtf8);
    char uriBuf[256];

    for (NSUInteger i = 0; i < assets.count; i++) {
        if (!isCurrent() || count >= limit) break;
        @autoreleasepool {
            PHAsset *asset = assets[i];
            NSString *key = EncodeID(asset.localIdentifier);
            nextCache[key] = asset;
            double cTime = asset.creationDate ? asset.creationDate.timeIntervalSince1970 : 0.0;
            double mTime = asset.modificationDate ? asset.modificationDate.timeIntervalSince1970 : cTime;
            const char *keyUtf8 = key.UTF8String;
            if (!keyUtf8) continue;
            int n;
            if (groupByMonth && cTime > 0.0) {
                time_t t = (time_t)cTime;
                struct tm lt;
                localtime_r(&t, &lt);
                n = snprintf(uriBuf, sizeof(uriBuf), "%.*s/%04d-%02d/%s",
                             (int)srcLen, srcUtf8, lt.tm_year + 1900, lt.tm_mon + 1, keyUtf8);
            } else {
                n = snprintf(uriBuf, sizeof(uriBuf), "%.*s/%s", (int)srcLen, srcUtf8, keyUtf8);
            }
            if (n <= 0 || (size_t)n >= sizeof(uriBuf)) continue;
            uint32_t len = (uint32_t)n;
            [buf appendBytes:&cTime length:8];
            [buf appendBytes:&mTime length:8];
            [buf appendBytes:&len length:4];
            [buf appendBytes:uriBuf length:len];
            count++;
        }
    }
    if (!isCurrent()) return;

    os_unfair_lock_lock(&photoLock);
    [assetCache addEntriesFromDictionary:nextCache];
    os_unfair_lock_unlock(&photoLock);

    memcpy(buf.mutableBytes, &count, sizeof(count));
    dispatch_async(dispatch_get_main_queue(), ^{ [target dispatchData:@"scanned" data:buf number:generation]; });
}

void LPPhotoScan(NSString *source, uint64_t limit, int64_t generation, bool (^isCurrent)(void)) {
    LPHost *target = host;
    PHAuthorizationStatus status = [PHPhotoLibrary authorizationStatusForAccessLevel:PHAccessLevelReadWrite];
    if (status == PHAuthorizationStatusAuthorized || status == PHAuthorizationStatusLimited) {
        RunScan(target, source, limit, generation, isCurrent);
        return;
    }
    if (status == PHAuthorizationStatusNotDetermined) {
        [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite handler:^(PHAuthorizationStatus granted) {
            if (!isCurrent()) return;
            if (granted == PHAuthorizationStatusAuthorized || granted == PHAuthorizationStatusLimited) {
                dispatch_async(dispatch_get_main_queue(), ^{ LPPhotoWatchHost(target); });
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    @autoreleasepool { RunScan(target, source, limit, generation, isCurrent); }
                });
            } else {
                dispatch_async(dispatch_get_main_queue(), ^{
                    uint32_t zero = 0;
                    [target dispatchData:@"scanned" data:[NSData dataWithBytes:&zero length:4] number:generation];
                    LPRunOnHost(target, ^BOOL { LPToastC("Allow Photos access in System Settings"); return YES; });
                });
            }
        }];
        return;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        uint32_t zero = 0;
        [target dispatchData:@"scanned" data:[NSData dataWithBytes:&zero length:4] number:generation];
        LPRunOnHost(target, ^BOOL { LPToastC("Allow Photos access in System Settings"); return YES; });
    });
}

LPImage *LPPhotoDecode(NSString *uri, BOOL full) {
    PHAsset *asset = AssetForURI(uri);
    if (!asset) return nil;
    __block LPImage *result = nil;
    PHImageRequestOptions *opts = [PHImageRequestOptions new];
    opts.synchronous = YES;
    opts.networkAccessAllowed = YES;
    opts.deliveryMode = PHImageRequestOptionsDeliveryModeHighQualityFormat;

    if (!full || asset.mediaType == PHAssetMediaTypeVideo) {
        opts.resizeMode = PHImageRequestOptionsResizeModeFast;
        CGSize sz = full ? CGSizeMake(MAX(1024, asset.pixelWidth), MAX(1024, asset.pixelHeight)) : CGSizeMake(360, 360);
        [PHImageManager.defaultManager requestImageForAsset:asset targetSize:sz
                                                contentMode:PHImageContentModeAspectFit options:opts
                                              resultHandler:^(NSImage *img, NSDictionary *info) {
            if (!img) return;
            LPImage *out = [LPImage new];
            out.image = img;
            out.pixels = (asset.pixelWidth > 0 && asset.pixelHeight > 0) ?
                NSMakeSize(asset.pixelWidth, asset.pixelHeight) : img.size;
            out.isVideo = (asset.mediaType == PHAssetMediaTypeVideo);
            out.duration = asset.duration;
            result = out;
        }];
        return result;
    }

    opts.version = PHImageRequestOptionsVersionCurrent;
    [PHImageManager.defaultManager requestImageDataAndOrientationForAsset:asset options:opts
        resultHandler:^(NSData *data, NSString *dataUTI, CGImagePropertyOrientation orientation, NSDictionary *info) {
        if (!data.length) return;
        result = LPDecodeData(data, dataUTI);
    }];
    return result;
}

void LPPhotoRequestPlayerItem(NSString *uri, void (^completion)(AVPlayerItem *item)) {
    PHAsset *asset = AssetForURI(uri);
    if (!asset || asset.mediaType != PHAssetMediaTypeVideo) { completion(nil); return; }
    PHVideoRequestOptions *opts = [PHVideoRequestOptions new];
    opts.networkAccessAllowed = YES;
    opts.deliveryMode = PHVideoRequestOptionsDeliveryModeAutomatic;
    [PHImageManager.defaultManager requestPlayerItemForVideo:asset options:opts
                                               resultHandler:^(AVPlayerItem *item, NSDictionary *info) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(item); });
    }];
}

void LPPhotoRequestLiveVideo(NSString *uri, void (^completion)(AVPlayerItem *item)) {
    PHAsset *asset = AssetForURI(uri);
    if (!asset || !(asset.mediaSubtypes & PHAssetMediaSubtypePhotoLive)) { completion(nil); return; }
    PHAssetResource *paired = nil;
    for (PHAssetResource *r in [PHAssetResource assetResourcesForAsset:asset]) {
        if (r.type == PHAssetResourceTypePairedVideo || r.type == PHAssetResourceTypeFullSizePairedVideo) {
            paired = r;
            if (r.type == PHAssetResourceTypeFullSizePairedVideo) break;
        }
    }
    if (!paired) { completion(nil); return; }
    NSURL *tmp = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
                                         [NSString stringWithFormat:@"redroom-live-%@.mov", NSUUID.UUID.UUIDString]]];
    PHAssetResourceRequestOptions *opts = [PHAssetResourceRequestOptions new];
    opts.networkAccessAllowed = YES;
    [PHAssetResourceManager.defaultManager writeDataForAssetResource:paired toFile:tmp options:opts
                                                   completionHandler:^(NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (err) {
                [NSFileManager.defaultManager removeItemAtURL:tmp error:nil];
                completion(nil);
                return;
            }
            completion([AVPlayerItem playerItemWithURL:tmp]);
        });
    }];
}

NSData *LPPhotoMetadata(NSString *uri) {
    PHAsset *asset = AssetForURI(uri);
    if (!asset) return [NSData data];
    __block NSData *rawData = nil;
    __block NSString *uti = nil;
    if (asset.mediaType == PHAssetMediaTypeImage) {
        PHImageRequestOptions *opts = [PHImageRequestOptions new];
        opts.synchronous = YES;
        opts.networkAccessAllowed = YES;
        opts.version = PHImageRequestOptionsVersionCurrent;
        opts.deliveryMode = PHImageRequestOptionsDeliveryModeHighQualityFormat;
        [PHImageManager.defaultManager requestImageDataAndOrientationForAsset:asset options:opts
            resultHandler:^(NSData *data, NSString *dataUTI, CGImagePropertyOrientation orientation, NSDictionary *info) {
            rawData = data;
            uti = dataUTI;
        }];
    }
    NSString *name = LPPhotoTitle(uri, YES);
    CLLocation *loc = asset.location;
    return LPPackPhotoMetadata(uri, name, rawData, uti,
                               asset.pixelWidth, asset.pixelHeight,
                               asset.creationDate, asset.modificationDate,
                               loc != nil, loc ? loc.coordinate.latitude : 0.0, loc ? loc.coordinate.longitude : 0.0);
}

void LPPhotoCopy(NSString *uri) {
    LPHost *target = host;
    LPImage *cached = [target.images cached:uri full:YES];
    void (^writeImage)(NSImage *) = ^(NSImage *img) {
        LPRunOnHost(target, ^BOOL {
            if (!img) { LPToastC("Couldn’t copy photo"); return YES; }
            NSData *tiff = img.TIFFRepresentation;
            if (!tiff) { LPToastC("Couldn’t copy photo"); return YES; }
            NSPasteboard *pb = NSPasteboard.generalPasteboard;
            [pb clearContents];
            [pb setData:tiff forType:NSPasteboardTypeTIFF];
            LPToastC("Copied");
            return YES;
        });
    };
    if (cached.image) { writeImage(cached.image); return; }
    [target.images request:uri full:YES priority:NSOperationQueuePriorityVeryHigh completion:^(LPImage *img) {
        writeImage(img.image);
    }];
}

void LPPhotoShare(NSString *uri, NSView *anchor) {
    LPHost *target = host;
    void (^present)(NSImage *) = ^(NSImage *img) {
        if (!img) return;
        NSSharingServicePicker *picker = [[NSSharingServicePicker alloc] initWithItems:@[img]];
        [picker showRelativeToRect:anchor.bounds ofView:anchor preferredEdge:NSRectEdgeMinY];
    };
    LPImage *cached = [target.images cached:uri full:YES];
    if (cached.image) { present(cached.image); return; }
    [target.images request:uri full:YES priority:NSOperationQueuePriorityVeryHigh completion:^(LPImage *img) {
        present(img.image);
    }];
}

void LPPhotoShareMany(NSArray<NSString *> *uris, NSView *anchor) {
    LPHost *target = host;
    NSMutableArray<NSImage *> *imgs = [NSMutableArray array];
    dispatch_group_t g = dispatch_group_create();
    for (NSString *uri in uris) {
        LPImage *cached = [target.images cached:uri full:YES];
        if (cached.image) { [imgs addObject:cached.image]; continue; }
        dispatch_group_enter(g);
        [target.images request:uri full:YES priority:NSOperationQueuePriorityHigh completion:^(LPImage *img) {
            if (img.image) [imgs addObject:img.image];
            dispatch_group_leave(g);
        }];
    }
    dispatch_group_notify(g, dispatch_get_main_queue(), ^{
        if (!imgs.count) return;
        NSSharingServicePicker *picker = [[NSSharingServicePicker alloc] initWithItems:imgs];
        [picker showRelativeToRect:anchor.bounds ofView:anchor preferredEdge:NSRectEdgeMinY];
    });
}

void LPPhotoDelete(NSString *uri) {
    LPPhotoDeleteMany(@[uri]);
}

void LPPhotoDeleteMany(NSArray<NSString *> *uris) {
    LPHost *target = host;
    NSMutableArray<PHAsset *> *assets = [NSMutableArray arrayWithCapacity:uris.count];
    for (NSString *u in uris) {
        PHAsset *a = AssetForURI(u);
        if (a && [a canPerformEditOperation:PHAssetEditOperationDelete]) [assets addObject:a];
    }
    if (!assets.count) return;
    [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{
        [PHAssetChangeRequest deleteAssets:assets];
    } completionHandler:^(BOOL success, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (success) {
                for (NSString *u in uris) [target.images invalidate:u];
                [target dispatch:@"changed" value:@"" number:0];
                LPRunOnHost(target, ^BOOL {
                    LPToast(assets.count == 1 ? @"Moved to Recently Deleted in Photos"
                            : [NSString stringWithFormat:@"Deleted %lu items from Photos", (unsigned long)assets.count]);
                    return YES;
                });
            }
        });
    }];
}

void LPPhotoToggleFavorite(NSString *uri) {
    LPPhotoToggleFavoriteMany(@[uri]);
}

void LPPhotoToggleFavoriteMany(NSArray<NSString *> *uris) {
    LPHost *target = host;
    NSMutableArray<PHAsset *> *assets = [NSMutableArray arrayWithCapacity:uris.count];
    BOOL anyNotFav = NO;
    for (NSString *u in uris) {
        PHAsset *a = AssetForURI(u);
        if (a && [a canPerformEditOperation:PHAssetEditOperationProperties]) {
            [assets addObject:a];
            if (!a.isFavorite) anyNotFav = YES;
        }
    }
    if (!assets.count) return;
    BOOL nextFav = anyNotFav;
    [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{
        for (PHAsset *a in assets) {
            PHAssetChangeRequest *req = [PHAssetChangeRequest changeRequestForAsset:a];
            req.favorite = nextFav;
        }
    } completionHandler:^(BOOL success, NSError *error) {
        if (!success) return;
        NSMutableArray<NSString *> *ids = [NSMutableArray arrayWithCapacity:uris.count];
        for (NSString *u in uris) [ids addObject:DecodeID(u.lastPathComponent)];
        PHFetchResult<PHAsset *> *refreshed = [PHAsset fetchAssetsWithLocalIdentifiers:ids options:nil];
        EnsureCaches();
        os_unfair_lock_lock(&photoLock);
        for (PHAsset *a in refreshed) assetCache[EncodeID(a.localIdentifier)] = a;
        os_unfair_lock_unlock(&photoLock);
        dispatch_async(dispatch_get_main_queue(), ^{
            LPRunOnHost(target, ^BOOL {
                if (assets.count == 1) LPToast(nextFav ? @"Added to Favorites" : @"Removed from Favorites");
                else LPToast([NSString stringWithFormat:@"%@ %lu items",
                              nextFav ? @"Favorited" : @"Unfavorited", (unsigned long)assets.count]);
                return YES;
            });
            [target dispatch:@"sync" value:@"" number:0];
        });
    }];
}

LP_DIRECT_MEMBERS
@interface LPPhotoObserver : NSObject <PHPhotoLibraryChangeObserver>
@property (nonatomic, weak) LPHost *target;
@end
@implementation LPPhotoObserver
- (void)photoLibraryDidChange:(PHChange *)changeInstance {
    LPHost *t = _target;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (t && t.photoObserver == self) [t dispatch:@"changed" value:@"" number:0];
    });
}
@end

void LPPhotoWatchHost(LPHost *target) {
    if (!target || target.photoObserver || !IsAuthorized()) return;
    LPPhotoObserver *obs = [LPPhotoObserver new];
    obs.target = target;
    target.photoObserver = obs;
    [PHPhotoLibrary.sharedPhotoLibrary registerChangeObserver:obs];
}

void LPPhotoStopWatchHost(LPHost *target) {
    if (!target || !target.photoObserver) return;
    [PHPhotoLibrary.sharedPhotoLibrary unregisterChangeObserver:target.photoObserver];
    target.photoObserver = nil;
}

void LPPhotoPopulateMenu(NSMenu *menu) {
    while (menu.numberOfItems > 3) [menu removeItemAtIndex:menu.numberOfItems - 1];
    if (!IsAuthorized()) return;
    PHFetchOptions *opts = [PHFetchOptions new];
    opts.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"localizedTitle" ascending:YES]];
    PHFetchResult<PHAssetCollection *> *albums =
        [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum
                                                 subtype:PHAssetCollectionSubtypeAlbumRegular
                                                 options:opts];
    if (!albums.count) return;
    EnsureCaches();
    BOOL addedSep = NO;
    for (PHAssetCollection *col in albums) {
        if (!col.localizedTitle.length) continue;
        PHFetchOptions *countOpts = [PHFetchOptions new];
        countOpts.predicate = [NSPredicate predicateWithFormat:@"mediaType == %d OR mediaType == %d",
                               PHAssetMediaTypeImage, PHAssetMediaTypeVideo];
        countOpts.fetchLimit = 1;
        if (![PHAsset fetchAssetsInAssetCollection:col options:countOpts].count) continue;
        if (!addedSep) { [menu addItem:NSMenuItem.separatorItem]; addedSep = YES; }
        NSString *key = EncodeID(col.localIdentifier);
        os_unfair_lock_lock(&photoLock);
        albumNames[key] = col.localizedTitle;
        os_unfair_lock_unlock(&photoLock);
        NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:col.localizedTitle action:@selector(send:) keyEquivalent:@""];
        item.identifier = @"photos";
        item.representedObject = [@"ph://album/" stringByAppendingString:key];
        item.target = appDelegate;
        [menu addItem:item];
    }
}
