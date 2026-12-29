#import "SS16Preferences.h"
#import <CoreFoundation/CoreFoundation.h>

NSString *const SS16AssetsDir = @"/var/jb/Library/Application Support/SpatialScene16";
// /var/jb/Library/Preferences is root:wheel 0755 on rootless iOS, so the App
// (running as mobile) cannot write there. Keep preferences alongside the layers.
NSString *const SS16PrefsPath = @"/var/jb/Library/Application Support/SpatialScene16/prefs.plist";
NSString *const SS16PrefsChangedDarwinNotification = @"com.spatialscene16.prefschanged";
NSString *const SS16PrefsChangedNotification = @"SS16PrefsChangedNotification";
NSString *const SS16RestoreDarwinNotification = @"com.spatialscene16.restore";
NSString *const SS16WallpaperBackupDir = @"/var/jb/Library/Application Support/SpatialScene16/wallpaper-backup";

static NSString *const kSS16LayerFarName = @"layer_far.jpg";
static NSString *const kSS16LayerMidName = @"layer_mid.png";
static NSString *const kSS16LayerNearName = @"layer_near.png";
static NSString *const kSS16SpringBoardDir = @"/var/mobile/Library/SpringBoard";

static NSArray<NSString *> *SS16LayerFileNames(void) {
    return @[kSS16LayerFarName, kSS16LayerMidName, kSS16LayerNearName];
}

static NSArray<NSString *> *SS16WallpaperFiles(void) {
    return @[@"LockBackground.cpbitmap",
             @"LockBackgrounddark.cpbitmap",
             @"OriginalLockBackground.cpbitmap",
             @"OriginalLockBackgrounddark.cpbitmap"];
}

@interface SS16Preferences ()
@property (nonatomic, strong) NSMutableDictionary *dictionary;
- (void)ss16_migrateLegacyLayers;
- (void)ss16_discardDraftForScene:(SS16SceneTarget)scene;
@end

@implementation SS16Preferences

+ (instancetype)sharedInstance {
    static SS16Preferences *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _dictionary = [NSMutableDictionary dictionary];
        [self reload];
        [self ss16_migrateLegacyLayers];
    }
    return self;
}

- (void)reload {
    NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:SS16PrefsPath];
    @synchronized (self) {
        [_dictionary removeAllObjects];
        if (disk) {
            [_dictionary addEntriesFromDictionary:disk];
        }
        _enabled = [self ss16_boolForKey:@"enabled" default:YES];
        // Kept for backwards compatibility with 1.1.0 prefs; the tweak now
        // enables any scene that has valid layers, so both default to YES.
        _applyToLockScreen = [self ss16_boolForKey:@"applyToLockScreen" default:YES];
        _applyToHomeScreen = [self ss16_boolForKey:@"applyToHomeScreen" default:YES];
        _parallaxStrength = [self ss16_numberForKey:@"parallaxStrength" default:22.0];
        _tiltAngle = [self ss16_numberForKey:@"tiltAngle" default:4.0];
        _backgroundBlur = [self ss16_numberForKey:@"backgroundBlur" default:8.0];
        _deadZone = [self ss16_numberForKey:@"deadZone" default:0.04];
        _smoothing = [self ss16_numberForKey:@"smoothing" default:0.22];
        // Calibration: the pose the user calls "60 degrees from horizontal"
        // corresponds to ~40 degrees of raw accelerometer tilt, so the near
        // and far layers coincide at 40 degrees of sensor tilt. Exposed as a
        // slider so the exact alignment point can be fine-tuned in the App.
        _alignTiltDeg = [self ss16_numberForKey:@"alignTiltDeg" default:40.0];
        _pauseWhenScreenOff = [self ss16_boolForKey:@"pauseWhenScreenOff" default:YES];
        NSInteger editScene = (NSInteger)[self ss16_numberForKey:@"activeEditScene" default:0];
        _activeEditScene = (editScene == SS16SceneTargetHome) ? SS16SceneTargetHome : SS16SceneTargetLock;
    }
}

- (BOOL)ss16_boolForKey:(NSString *)key default:(BOOL)fallback {
    id value = _dictionary[key];
    return value ? [value boolValue] : fallback;
}

- (CGFloat)ss16_numberForKey:(NSString *)key default:(CGFloat)fallback {
    id value = _dictionary[key];
    return value ? [value doubleValue] : fallback;
}

- (void)saveWithoutApplying {
    @synchronized (self) {
        _dictionary[@"enabled"] = @(_enabled);
        _dictionary[@"applyToLockScreen"] = @(_applyToLockScreen);
        _dictionary[@"applyToHomeScreen"] = @(_applyToHomeScreen);
        _dictionary[@"parallaxStrength"] = @(_parallaxStrength);
        _dictionary[@"tiltAngle"] = @(_tiltAngle);
        _dictionary[@"backgroundBlur"] = @(_backgroundBlur);
        _dictionary[@"deadZone"] = @(_deadZone);
        _dictionary[@"smoothing"] = @(_smoothing);
        _dictionary[@"alignTiltDeg"] = @(_alignTiltDeg);
        _dictionary[@"pauseWhenScreenOff"] = @(_pauseWhenScreenOff);
        _dictionary[@"activeEditScene"] = @(_activeEditScene);
        [_dictionary writeToFile:SS16PrefsPath atomically:YES];
    }
}

- (void)save {
    [self saveWithoutApplying];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.spatialscene16.prefschanged"),
                                         NULL, NULL, true);
}

#pragma mark - Scene paths

+ (NSString *)sceneDisplayName:(SS16SceneTarget)scene {
    return scene == SS16SceneTargetHome ? @"桌面" : @"锁屏";
}

- (NSString *)assetsDirForScene:(SS16SceneTarget)scene draft:(BOOL)draft {
    NSString *folder;
    if (scene == SS16SceneTargetHome) {
        folder = draft ? @"draft_home" : @"home";
    } else {
        folder = draft ? @"draft_lock" : @"lock";
    }
    return [SS16AssetsDir stringByAppendingPathComponent:folder];
}

- (NSString *)layerPathForIndex:(NSInteger)index scene:(SS16SceneTarget)scene draft:(BOOL)draft {
    NSString *name = nil;
    if (index == 0) name = kSS16LayerFarName;
    else if (index == 1) name = kSS16LayerMidName;
    else if (index == 2) name = kSS16LayerNearName;
    return name ? [[self assetsDirForScene:scene draft:draft] stringByAppendingPathComponent:name] : nil;
}

- (NSString *)layerPathForIndex:(NSInteger)index scene:(SS16SceneTarget)scene {
    return [self layerPathForIndex:index scene:scene draft:NO];
}

- (NSString *)layerPathForIndex:(NSInteger)index {
    return [self layerPathForIndex:index scene:SS16SceneTargetLock draft:NO];
}

- (BOOL)ss16_hasLayersInDir:(NSString *)dir {
    // Background-only scenes have far + no near/mid, which is a valid wallpaper.
    return [[NSFileManager defaultManager] fileExistsAtPath:[dir stringByAppendingPathComponent:kSS16LayerFarName]];
}

- (BOOL)ss16_hasForegroundInDir:(NSString *)dir {
    return [[NSFileManager defaultManager] fileExistsAtPath:[dir stringByAppendingPathComponent:kSS16LayerNearName]];
}

- (BOOL)hasValidLayersForScene:(SS16SceneTarget)scene {
    return [self ss16_hasLayersInDir:[self assetsDirForScene:scene draft:NO]];
}

- (BOOL)hasForegroundForScene:(SS16SceneTarget)scene {
    return [self ss16_hasForegroundInDir:[self assetsDirForScene:scene draft:NO]];
}

- (BOOL)hasDraftForegroundForScene:(SS16SceneTarget)scene {
    return [self ss16_hasForegroundInDir:[self assetsDirForScene:scene draft:YES]];
}

- (BOOL)hasDraftLayersForScene:(SS16SceneTarget)scene {
    return [self ss16_hasLayersInDir:[self assetsDirForScene:scene draft:YES]];
}

- (BOOL)hasAnyDraftLayers {
    return [self hasDraftLayersForScene:SS16SceneTargetLock] ||
           [self hasDraftLayersForScene:SS16SceneTargetHome];
}

- (BOOL)hasValidLayers {
    return [self hasValidLayersForScene:SS16SceneTargetLock];
}

- (NSInteger)layerModeForScene:(SS16SceneTarget)scene {
    NSString *key = scene == SS16SceneTargetHome ? @"layerMode_home" : @"layerMode_lock";
    id value = _dictionary[key];
    if (value) return [value integerValue];
    if (scene == SS16SceneTargetLock) {
        id legacy = _dictionary[@"layerMode"];
        if (legacy) return [legacy integerValue];
    }
    return 0;
}

- (void)setLayerMode:(NSInteger)mode forScene:(SS16SceneTarget)scene {
    @synchronized (self) {
        NSString *key = scene == SS16SceneTargetHome ? @"layerMode_home" : @"layerMode_lock";
        _dictionary[key] = @(mode);
    }
}

- (NSInteger)layerMode {
    return [self layerModeForScene:SS16SceneTargetLock];
}

- (void)setLayerMode:(NSInteger)layerMode {
    [self setLayerMode:layerMode forScene:SS16SceneTargetLock];
}

#pragma mark - Draft commit / discard

- (void)ss16_discardDraftForScene:(SS16SceneTarget)scene {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = [self assetsDirForScene:scene draft:YES];
    for (NSString *name in SS16LayerFileNames()) {
        [fm removeItemAtPath:[dir stringByAppendingPathComponent:name] error:nil];
    }
}

- (void)discardDrafts {
    [self ss16_discardDraftForScene:SS16SceneTargetLock];
    [self ss16_discardDraftForScene:SS16SceneTargetHome];
}

- (void)commitDraftForScene:(SS16SceneTarget)scene {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *src = [self assetsDirForScene:scene draft:YES];
    NSString *dst = [self assetsDirForScene:scene draft:NO];
    BOOL hasDraft = [self hasDraftLayersForScene:scene];
    if (!hasDraft) return;
    // A draft is the complete state of the scene: clear stale layer files first
    // so switching from two-layer (with foreground) to background-only really
    // removes the old foreground layer.
    [fm createDirectoryAtPath:dst withIntermediateDirectories:YES attributes:nil error:nil];
    for (NSString *name in SS16LayerFileNames()) {
        [fm removeItemAtPath:[dst stringByAppendingPathComponent:name] error:nil];
    }
    for (NSString *name in SS16LayerFileNames()) {
        NSString *from = [src stringByAppendingPathComponent:name];
        if (![fm fileExistsAtPath:from]) continue;
        NSString *to = [dst stringByAppendingPathComponent:name];
        [fm copyItemAtPath:from toPath:to error:nil];
    }
    [self ss16_discardDraftForScene:scene];
}

- (void)commitAllDrafts {
    BOOL hasLock = [self hasDraftLayersForScene:SS16SceneTargetLock];
    BOOL hasHome = [self hasDraftLayersForScene:SS16SceneTargetHome];
    if (!hasLock && !hasHome) return;
    if (hasLock) [self commitDraftForScene:SS16SceneTargetLock];
    if (hasHome) [self commitDraftForScene:SS16SceneTargetHome];
    self.enabled = YES;
    [self save];
}

#pragma mark - 1.1.0 legacy migration

- (void)ss16_migrateLegacyLayers {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *rootFar = [SS16AssetsDir stringByAppendingPathComponent:kSS16LayerFarName];
    NSString *rootNear = [SS16AssetsDir stringByAppendingPathComponent:kSS16LayerNearName];
    if (![fm fileExistsAtPath:rootFar] && ![fm fileExistsAtPath:rootNear]) return;

    NSMutableArray<NSNumber *> *targets = [NSMutableArray array];
    if (_applyToHomeScreen && !_applyToLockScreen) {
        [targets addObject:@(SS16SceneTargetHome)];
    } else if (_applyToHomeScreen && _applyToLockScreen) {
        [targets addObject:@(SS16SceneTargetLock)];
        [targets addObject:@(SS16SceneTargetHome)];
    } else {
        [targets addObject:@(SS16SceneTargetLock)];
    }
    for (NSNumber *target in targets) {
        SS16SceneTarget scene = (SS16SceneTarget)target.integerValue;
        NSString *dstDir = [self assetsDirForScene:scene draft:NO];
        if ([self ss16_hasLayersInDir:dstDir]) continue;
        [fm createDirectoryAtPath:dstDir withIntermediateDirectories:YES attributes:nil error:nil];
        for (NSString *name in SS16LayerFileNames()) {
            NSString *src = [SS16AssetsDir stringByAppendingPathComponent:name];
            if (![fm fileExistsAtPath:src]) continue;
            NSString *dst = [dstDir stringByAppendingPathComponent:name];
            [fm removeItemAtPath:dst error:nil];
            [fm copyItemAtPath:src toPath:dst error:nil];
        }
        [self setLayerMode:[self layerModeForScene:SS16SceneTargetLock] forScene:scene];
    }
    for (NSString *name in SS16LayerFileNames()) {
        [fm removeItemAtPath:[SS16AssetsDir stringByAppendingPathComponent:name] error:nil];
    }
    [self saveWithoutApplying];
}

#pragma mark - Wallpaper restore / uninstall cleanup

+ (BOOL)backupSystemWallpaperIfNeeded {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *marker = [SS16WallpaperBackupDir stringByAppendingPathComponent:@"backup.info"];
    if ([fm fileExistsAtPath:marker]) return YES;
    [fm createDirectoryAtPath:SS16WallpaperBackupDir
      withIntermediateDirectories:YES
                       attributes:nil
                            error:nil];
    BOOL any = NO;
    for (NSString *name in SS16WallpaperFiles()) {
        NSString *src = [kSS16SpringBoardDir stringByAppendingPathComponent:name];
        if (![fm fileExistsAtPath:src]) continue;
        NSString *dst = [SS16WallpaperBackupDir stringByAppendingPathComponent:name];
        [fm removeItemAtPath:dst error:nil];
        if ([fm copyItemAtPath:src toPath:dst error:nil]) {
            [fm setAttributes:@{NSFilePosixPermissions: @(0600)} ofItemAtPath:dst error:nil];
            any = YES;
        }
    }
    if (any) {
        NSDictionary *info = @{@"date": [NSDate date],
                               @"files": SS16WallpaperFiles(),
                               @"note": @"Original SpringBoard lock wallpaper captured before SpatialScene16 was applied"};
        [info writeToFile:marker atomically:YES];
    }
    return any;
}

+ (BOOL)restoreSystemWallpaper {
    NSFileManager *fm = [NSFileManager defaultManager];
    BOOL any = NO;
    for (NSString *name in SS16WallpaperFiles()) {
        NSString *src = [SS16WallpaperBackupDir stringByAppendingPathComponent:name];
        if (![fm fileExistsAtPath:src]) continue;
        NSString *dst = [kSS16SpringBoardDir stringByAppendingPathComponent:name];
        [fm removeItemAtPath:dst error:nil];
        if ([fm copyItemAtPath:src toPath:dst error:nil]) {
            [fm setAttributes:@{NSFilePosixPermissions: @(0600)} ofItemAtPath:dst error:nil];
            any = YES;
        }
    }
    return any;
}

+ (void)requestTweakRestore {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         (__bridge CFStringRef)SS16RestoreDarwinNotification,
                                         NULL, NULL, true);
}

+ (void)clearGeneratedAssets {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *folder in @[@"lock", @"home", @"draft_lock", @"draft_home"]) {
        NSString *dir = [SS16AssetsDir stringByAppendingPathComponent:folder];
        for (NSString *name in SS16LayerFileNames()) {
            [fm removeItemAtPath:[dir stringByAppendingPathComponent:name] error:nil];
        }
    }
    for (NSString *name in SS16LayerFileNames()) {
        [fm removeItemAtPath:[SS16AssetsDir stringByAppendingPathComponent:name] error:nil];
    }
    [fm removeItemAtPath:SS16PrefsPath error:nil];
    [self requestTweakRestore];
}

@end
