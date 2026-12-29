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

static NSArray<NSString *> *SS16WallpaperFiles(void) {
    return @[@"LockBackground.cpbitmap",
             @"LockBackgrounddark.cpbitmap",
             @"OriginalLockBackground.cpbitmap",
             @"OriginalLockBackgrounddark.cpbitmap"];
}

@interface SS16Preferences ()
@property (nonatomic, strong) NSMutableDictionary *dictionary;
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
        _applyToLockScreen = [self ss16_boolForKey:@"applyToLockScreen" default:YES];
        _applyToHomeScreen = [self ss16_boolForKey:@"applyToHomeScreen" default:NO];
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
        _layerMode = (NSInteger)[self ss16_numberForKey:@"layerMode" default:0];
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

- (void)save {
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
        _dictionary[@"layerMode"] = @(_layerMode);
        [_dictionary writeToFile:SS16PrefsPath atomically:YES];
    }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.spatialscene16.prefschanged"),
                                         NULL, NULL, true);
}

- (NSString *)layerPathForIndex:(NSInteger)index {
    NSString *name = nil;
    if (index == 0) {
        name = kSS16LayerFarName;
    } else if (index == 1) {
        name = kSS16LayerMidName;
    } else if (index == 2) {
        name = kSS16LayerNearName;
    }
    return name ? [SS16AssetsDir stringByAppendingPathComponent:name] : nil;
}

- (BOOL)hasValidLayers {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *far = [self layerPathForIndex:0];
    NSString *near = [self layerPathForIndex:2];
    if (!far || !near || ![fm fileExistsAtPath:far] || ![fm fileExistsAtPath:near]) {
        return NO;
    }
    if (_layerMode == 2) {
        NSString *mid = [self layerPathForIndex:1];
        return mid && [fm fileExistsAtPath:mid];
    }
    return YES;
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
    for (NSString *name in @[kSS16LayerFarName, kSS16LayerMidName, kSS16LayerNearName,
                             @"prefs.plist"]) {
        [fm removeItemAtPath:[SS16AssetsDir stringByAppendingPathComponent:name] error:nil];
    }
    [self requestTweakRestore];
}

@end
